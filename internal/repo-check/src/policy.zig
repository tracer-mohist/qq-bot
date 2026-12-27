const std = @import("std");
const Io = std.Io;
const Dir = Io.Dir;
const Allocator = std.mem.Allocator;
const fs = @import("fs.zig");

pub const Edge = struct {
    from: []const u8,
    to: []const u8,
};

pub const Policy = struct {
    zig_version: []const u8,
    fanout_review: u32,
    fanout_limit: u32,
    max_depth: u32,
    count_hidden: bool,
    long_copy_min: u32,
    commit_types: []const []const u8,
    branch_exact: []const []const u8,
    branch_prefixes: []const []const u8,
    tag_prefix: []const u8,
    runtime_copy_roots: []const []const u8,
    recognized_roots: []const []const u8,
    allowed_edges: []const Edge,
    fanout_target: u32 = 7,
    concept_target: u32 = 7,
    concept_review: u32 = 7,
    concept_limit: u32 = 9,
    concept_hard_fail: bool = false,
    review_fails_lint: bool = false,
    tree_child_limit: u32 = 7,
    concept_flag: u32 = 7,
    tree_files: []const []const u8 = &.{},
    root_visible_allow: []const []const u8 = &.{},
    forbidden_dir_names: []const []const u8 = &.{},
};

pub const Mapping = struct {
    id: []const u8,
    source: []const u8,
    view: []const u8,
    kind: []const u8,
};

pub const Projection = struct {
    mappings: []const Mapping,
};

pub fn loadPolicy(io: Io, dir: Dir, gpa: Allocator, arena: Allocator) !Policy {
    return loadZon(Policy, io, dir, gpa, arena, "config/policy.zon");
}

pub fn loadProjection(io: Io, dir: Dir, gpa: Allocator, arena: Allocator) !Projection {
    return loadZon(Projection, io, dir, gpa, arena, "config/projection.zon");
}

fn loadZon(comptime T: type, io: Io, dir: Dir, gpa: Allocator, arena: Allocator, path: []const u8) !T {
    const source = try fs.readFileAllocZ(io, dir, path, gpa);
    defer gpa.free(source);
    var diagnostics: std.zon.parse.Diagnostics = undefined;
    return std.zon.parse.fromSlice(T, .{
        .gpa = gpa,
        .arena = arena,
        .source = source,
        .diagnostics = &diagnostics,
    }) catch |err| switch (err) {
        error.OutOfMemory => return err,
        error.ParseZon => {
            diagnostics.log(path);
            return err;
        },
    };
}

pub fn loadRootList(io: Io, dir: Dir, gpa: Allocator) ![][]const u8 {
    const text = try fs.readFileAlloc(io, dir, "config/root.list", gpa);
    defer gpa.free(text);
    var roots: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (roots.items) |root| gpa.free(root);
        roots.deinit(gpa);
    }
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;
        try roots.append(gpa, try gpa.dupe(u8, line));
    }
    return roots.toOwnedSlice(gpa);
}

pub fn freeRootList(gpa: Allocator, roots: [][]const u8) void {
    for (roots) |root| gpa.free(root);
    gpa.free(roots);
}

pub fn contains(list: []const []const u8, value: []const u8) bool {
    for (list) |item| {
        if (std.mem.eql(u8, item, value)) return true;
    }
    return false;
}

pub fn hasPrefix(list: []const []const u8, value: []const u8) bool {
    for (list) |prefix| {
        if (std.mem.startsWith(u8, value, prefix) and value.len > prefix.len) return true;
    }
    return false;
}

test "root list parser skips comments" {
    const sample =
        \\# comment
        \\packages/qq-api
        \\
        \\internal/repo-check
        \\
    ;
    var roots: std.ArrayList([]const u8) = .empty;
    defer {
        for (roots.items) |root| std.testing.allocator.free(root);
        roots.deinit(std.testing.allocator);
    }
    var lines = std.mem.splitScalar(u8, sample, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;
        try roots.append(std.testing.allocator, try std.testing.allocator.dupe(u8, line));
    }
    try std.testing.expectEqual(@as(usize, 2), roots.items.len);
    try std.testing.expectEqualStrings("packages/qq-api", roots.items[0]);
}
