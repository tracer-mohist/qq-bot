const std = @import("std");
const Io = std.Io;
const Dir = Io.Dir;
const Allocator = std.mem.Allocator;
const fs = @import("fs.zig");
const policy = @import("policy.zig");
const text = @import("text.zig");

pub fn check(
    io: Io,
    root: Dir,
    gpa: Allocator,
    arena: Allocator,
    roots: [][]const u8,
    pol: policy.Policy,
    proj: policy.Projection,
    findings: *std.ArrayList(text.Finding),
) !void {
    for (proj.mappings) |mapping| {
        if (std.mem.eql(u8, mapping.kind, "zig_version")) {
            try checkZigVersion(io, root, gpa, roots, findings);
        } else if (std.mem.eql(u8, mapping.kind, "package_roots")) {
            try checkPackageRoots(io, root, gpa, roots, pol, findings);
        } else if (std.mem.eql(u8, mapping.kind, "ci_invokes_check")) {
            try checkCi(io, root, gpa, findings);
        } else if (std.mem.eql(u8, mapping.kind, "policy_zig_version")) {
            try checkPolicyVersion(io, root, gpa, pol, findings);
        } else if (std.mem.eql(u8, mapping.kind, "pr_template_sections")) {
            try checkPrTemplate(io, root, gpa, findings);
        } else if (std.mem.eql(u8, mapping.kind, "root_agents_pointer")) {
            try checkAgentsPointer(io, root, gpa, findings);
        } else if (std.mem.eql(u8, mapping.kind, "content_keys")) {
            try checkContentKeys(io, root, gpa, mapping, findings);
        } else {
            const message = try std.fmt.allocPrint(gpa, "unknown projection kind [{s}]", .{mapping.kind});
            defer gpa.free(message);
            try text.addFinding(gpa, findings, "config/projection.zon", message);
        }
    }
    _ = arena;
}

fn readTrimmed(io: Io, root: Dir, gpa: Allocator, path: []const u8) ![]u8 {
    const bytes = try fs.readFileAlloc(io, root, path, gpa);
    defer gpa.free(bytes);
    return gpa.dupe(u8, std.mem.trim(u8, bytes, " \t\r\n"));
}

fn checkZigVersion(io: Io, root: Dir, gpa: Allocator, roots: [][]const u8, findings: *std.ArrayList(text.Finding)) !void {
    const version = try readTrimmed(io, root, gpa, ".zig-version");
    defer gpa.free(version);
    try expectZonVersion(io, root, gpa, "build.zig.zon", version, findings);
    for (roots) |pkg| {
        const zon = try fs.join(gpa, &.{ pkg, "build.zig.zon" });
        defer gpa.free(zon);
        try expectZonVersion(io, root, gpa, zon, version, findings);
    }
}

fn expectZonVersion(
    io: Io,
    root: Dir,
    gpa: Allocator,
    zon_path: []const u8,
    version: []const u8,
    findings: *std.ArrayList(text.Finding),
) !void {
    const source = try fs.readFileAlloc(io, root, zon_path, gpa);
    defer gpa.free(source);
    const needle = try std.fmt.allocPrint(gpa, ".minimum_zig_version = \"{s}\"", .{version});
    defer gpa.free(needle);
    if (std.mem.indexOf(u8, source, needle) == null) {
        try text.addFinding(gpa, findings, zon_path, "minimum_zig_version does not match .zig-version");
    }
}

fn checkPackageRoots(
    io: Io,
    root: Dir,
    gpa: Allocator,
    roots: [][]const u8,
    pol: policy.Policy,
    findings: *std.ArrayList(text.Finding),
) !void {
    for (roots) |pkg| {
        if (!policy.contains(pol.recognized_roots, pkg)) {
            try text.addFinding(gpa, findings, pkg, "root.list entry is not a recognized package root");
        }
        if (!fs.isDir(io, root, pkg)) {
            try text.addFinding(gpa, findings, pkg, "root.list entry is not a directory");
        }
    }
    const parents = [_][]const u8{ "apps", "packages", "internal" };
    for (parents) |parent| {
        var dir = root.openDir(io, parent, .{ .iterate = true }) catch continue;
        defer dir.close(io);
        var it = dir.iterate();
        while (try it.next(io)) |entry| {
            if (entry.kind != .directory) continue;
            const path = try fs.join(gpa, &.{ parent, entry.name });
            defer gpa.free(path);
            var listed = false;
            for (roots) |item| {
                if (std.mem.eql(u8, item, path)) listed = true;
            }
            if (!listed) {
                try text.addFinding(gpa, findings, path, "module directory is missing from config/root.list");
            }
        }
    }
}

fn checkCi(io: Io, root: Dir, gpa: Allocator, findings: *std.ArrayList(text.Finding)) !void {
    const path = ".github/workflows/check.yml";
    const source = try fs.readFileAlloc(io, root, path, gpa);
    defer gpa.free(source);
    if (std.mem.indexOf(u8, source, "zig build check") == null) {
        try text.addFinding(gpa, findings, path, "workflow must invoke zig build check");
    }
    if (std.mem.indexOf(u8, source, "contents: read") == null) {
        try text.addFinding(gpa, findings, path, "workflow must set permissions contents: read");
    }
}

fn checkPolicyVersion(io: Io, root: Dir, gpa: Allocator, pol: policy.Policy, findings: *std.ArrayList(text.Finding)) !void {
    const version = try readTrimmed(io, root, gpa, ".zig-version");
    defer gpa.free(version);
    if (!std.mem.eql(u8, version, pol.zig_version)) {
        try text.addFinding(gpa, findings, "config/policy.zon", "policy zig_version does not match .zig-version");
    }
}

fn checkPrTemplate(io: Io, root: Dir, gpa: Allocator, findings: *std.ArrayList(text.Finding)) !void {
    const path = ".github/PULL_REQUEST_TEMPLATE.md";
    const source = try fs.readFileAlloc(io, root, path, gpa);
    defer gpa.free(source);
    const sections = [_][]const u8{ "## Objective", "## Scope", "## Implementation", "## Modifications", "## Verification" };
    for (sections) |section| {
        if (std.mem.indexOf(u8, source, section) == null) {
            try text.addFinding(gpa, findings, path, "pull request template is missing a required section");
            return;
        }
    }
}

fn checkAgentsPointer(io: Io, root: Dir, gpa: Allocator, findings: *std.ArrayList(text.Finding)) !void {
    const source = try fs.readFileAlloc(io, root, "AGENTS.md", gpa);
    defer gpa.free(source);
    if (std.mem.indexOf(u8, source, ".agents/AGENTS.md") == null) {
        try text.addFinding(gpa, findings, "AGENTS.md", "root AGENTS.md must point at .agents/AGENTS.md");
    }
}

fn checkContentKeys(
    io: Io,
    root: Dir,
    gpa: Allocator,
    mapping: policy.Mapping,
    findings: *std.ArrayList(text.Finding),
) !void {
    const catalog_path = mapping.source;
    const pkg = mapping.view;
    const prompts_path = try fs.join(gpa, &.{ pkg, "prompts" });
    defer gpa.free(prompts_path);
    const copy_path = try fs.join(gpa, &.{ pkg, "copy" });
    defer gpa.free(copy_path);

    const has_catalog = fs.exists(io, root, catalog_path);
    const has_prompts = fs.isDir(io, root, prompts_path);
    const has_copy = fs.isDir(io, root, copy_path);
    if (!has_catalog and !has_prompts and !has_copy) return;
    if (!has_catalog) {
        try text.addFinding(gpa, findings, catalog_path, "content catalog is missing");
        return;
    }

    const source = try fs.readFileAlloc(io, root, catalog_path, gpa);
    defer gpa.free(source);

    var keys: std.ArrayList([]const u8) = .empty;
    defer {
        for (keys.items) |key| gpa.free(key);
        keys.deinit(gpa);
    }
    try collectCatalogKeys(gpa, source, &keys);
    if (keys.items.len == 0) {
        try text.addFinding(gpa, findings, catalog_path, "content catalog Key enum is empty");
        return;
    }

    var expected: std.ArrayList([]const u8) = .empty;
    defer {
        for (expected.items) |path| gpa.free(path);
        expected.deinit(gpa);
    }
    for (keys.items) |key| {
        const path = expectedContentPath(gpa, key) catch |err| switch (err) {
            error.OutOfMemory => return err,
            error.InvalidContentKey => {
                try text.addFinding(gpa, findings, catalog_path, "content key must start with prompt_ or copy_");
                continue;
            },
        };
        try expected.append(gpa, path);
        const full = try fs.join(gpa, &.{ pkg, path });
        defer gpa.free(full);
        if (!fs.exists(io, root, full)) {
            try text.addFinding(gpa, findings, full, "catalog key has no content file");
        }
    }

    try expectCatalogEntries(gpa, catalog_path, source, keys.items, findings);
    try expectContentDir(io, root, gpa, pkg, "prompts", expected.items, findings);
    try expectContentDir(io, root, gpa, pkg, "copy", expected.items, findings);
}

fn collectCatalogKeys(gpa: Allocator, source: []const u8, keys: *std.ArrayList([]const u8)) !void {
    const start_marker = "pub const Key = enum";
    const start = std.mem.indexOf(u8, source, start_marker) orelse return;
    const brace = std.mem.indexOfScalarPos(u8, source, start, '{') orelse return;
    const end = std.mem.indexOfScalarPos(u8, source, brace, '}') orelse return;
    var lines = std.mem.splitScalar(u8, source[brace + 1 .. end], '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r,");
        if (line.len == 0 or std.mem.startsWith(u8, line, "//")) continue;
        var name_end: usize = 0;
        while (name_end < line.len and (std.ascii.isAlphanumeric(line[name_end]) or line[name_end] == '_')) name_end += 1;
        if (name_end == 0) continue;
        try keys.append(gpa, try gpa.dupe(u8, line[0..name_end]));
    }
}

fn expectedContentPath(gpa: Allocator, key: []const u8) ![]u8 {
    if (std.mem.startsWith(u8, key, "prompt_")) {
        const kebab = try snakeToKebab(gpa, key["prompt_".len..]);
        defer gpa.free(kebab);
        return std.fmt.allocPrint(gpa, "prompts/{s}.txt", .{kebab});
    }
    if (std.mem.startsWith(u8, key, "copy_")) {
        const kebab = try snakeToKebab(gpa, key["copy_".len..]);
        defer gpa.free(kebab);
        return std.fmt.allocPrint(gpa, "copy/{s}.txt", .{kebab});
    }
    return error.InvalidContentKey;
}

fn snakeToKebab(gpa: Allocator, snake: []const u8) ![]u8 {
    const out = try gpa.dupe(u8, snake);
    for (out) |*c| {
        if (c.* == '_') c.* = '-';
    }
    return out;
}

fn expectCatalogEntries(
    gpa: Allocator,
    catalog_path: []const u8,
    source: []const u8,
    keys: []const []const u8,
    findings: *std.ArrayList(text.Finding),
) !void {
    var paths: std.ArrayList([]const u8) = .empty;
    defer {
        for (paths.items) |path| gpa.free(path);
        paths.deinit(gpa);
    }
    var search_from: usize = 0;
    const marker = ".path = \"";
    while (std.mem.indexOfPos(u8, source, search_from, marker)) |idx| {
        const start = idx + marker.len;
        const end = std.mem.indexOfScalarPos(u8, source, start, '"') orelse break;
        try paths.append(gpa, try gpa.dupe(u8, source[start..end]));
        search_from = end + 1;
    }
    if (paths.items.len == 0) return;
    if (paths.items.len != keys.len) {
        try text.addFinding(gpa, findings, catalog_path, "catalog entries must match Key variants one-to-one");
    }
    for (keys) |key| {
        const expected = expectedContentPath(gpa, key) catch |err| switch (err) {
            error.OutOfMemory => return err,
            error.InvalidContentKey => continue,
        };
        defer gpa.free(expected);
        var found = false;
        for (paths.items) |path| {
            if (std.mem.eql(u8, path, expected)) found = true;
        }
        if (!found) {
            try text.addFinding(gpa, findings, catalog_path, "catalog entry path does not match key");
        }
    }
}

fn expectContentDir(
    io: Io,
    root: Dir,
    gpa: Allocator,
    pkg: []const u8,
    dirname: []const u8,
    expected: []const []const u8,
    findings: *std.ArrayList(text.Finding),
) !void {
    const dir_path = try fs.join(gpa, &.{ pkg, dirname });
    defer gpa.free(dir_path);
    var dir = root.openDir(io, dir_path, .{ .iterate = true }) catch {
        var needed = false;
        const prefix = try std.fmt.allocPrint(gpa, "{s}/", .{dirname});
        defer gpa.free(prefix);
        for (expected) |path| {
            if (std.mem.startsWith(u8, path, prefix)) needed = true;
        }
        if (needed) try text.addFinding(gpa, findings, dir_path, "content directory is missing");
        return;
    };
    defer dir.close(io);

    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, ".txt")) {
            const path = try fs.join(gpa, &.{ dir_path, entry.name });
            defer gpa.free(path);
            try text.addFinding(gpa, findings, path, "unexpected content directory entry");
            continue;
        }
        const rel = try std.fmt.allocPrint(gpa, "{s}/{s}", .{ dirname, entry.name });
        defer gpa.free(rel);
        var found = false;
        for (expected) |path| {
            if (std.mem.eql(u8, path, rel)) found = true;
        }
        if (!found) {
            const path = try fs.join(gpa, &.{ pkg, rel });
            defer gpa.free(path);
            try text.addFinding(gpa, findings, path, "content file has no catalog key");
        }
    }
}

test "pr template section names" {
    const section = "## Verification";
    try std.testing.expect(std.mem.startsWith(u8, section, "## "));
}

test "content key paths follow kebab-case files" {
    const gpa = std.testing.allocator;
    const prompt = try expectedContentPath(gpa, "prompt_system");
    defer gpa.free(prompt);
    try std.testing.expectEqualStrings("prompts/system.txt", prompt);
    const copy = try expectedContentPath(gpa, "copy_unknown_command");
    defer gpa.free(copy);
    try std.testing.expectEqualStrings("copy/unknown-command.txt", copy);
}

test "catalog key parser reads enum variants" {
    const gpa = std.testing.allocator;
    const source =
        \\pub const Key = enum {
        \\    prompt_system,
        \\    copy_help,
        \\};
        \\
    ;
    var keys: std.ArrayList([]const u8) = .empty;
    defer {
        for (keys.items) |key| gpa.free(key);
        keys.deinit(gpa);
    }
    try collectCatalogKeys(gpa, source, &keys);
    try std.testing.expectEqual(@as(usize, 2), keys.items.len);
    try std.testing.expectEqualStrings("prompt_system", keys.items[0]);
    try std.testing.expectEqualStrings("copy_help", keys.items[1]);
}
