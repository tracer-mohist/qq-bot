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

test "pr template section names" {
    const section = "## Verification";
    try std.testing.expect(std.mem.startsWith(u8, section, "## "));
}
