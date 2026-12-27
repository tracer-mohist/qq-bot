const std = @import("std");
const Io = std.Io;
const Dir = Io.Dir;
const Allocator = std.mem.Allocator;
const fs = @import("fs.zig");
const policy = @import("policy.zig");
const text = @import("text.zig");

const max_parent_steps = 20;

const ModuleName = struct {
    name: []const u8,
    root: []const u8,
};

pub fn checkDag(
    io: Io,
    root: Dir,
    gpa: Allocator,
    roots: [][]const u8,
    pol: policy.Policy,
    findings: *std.ArrayList(text.Finding),
) !void {
    var edges: std.ArrayList(policy.Edge) = .empty;
    defer {
        for (edges.items) |edge| {
            gpa.free(edge.from);
            gpa.free(edge.to);
        }
        edges.deinit(gpa);
    }

    var modules: std.ArrayList(ModuleName) = .empty;
    defer {
        for (modules.items) |module| gpa.free(module.name);
        modules.deinit(gpa);
    }
    try collectModuleNames(io, root, gpa, pol, &modules);

    for (roots) |pkg| {
        const zon_path = try fs.join(gpa, &.{ pkg, "build.zig.zon" });
        defer gpa.free(zon_path);
        if (!fs.exists(io, root, zon_path)) {
            try text.addFinding(gpa, findings, zon_path, "missing build.zig.zon");
            continue;
        }
        try collectPathDeps(io, root, gpa, pkg, zon_path, &edges, findings);
        try collectSourceEdges(io, root, gpa, pkg, pol, modules.items, &edges, findings);
    }

    for (edges.items) |edge| {
        if (!edgeAllowed(pol, edge)) {
            const message = try std.fmt.allocPrint(gpa, "disallowed dependency edge to {s}", .{edge.to});
            defer gpa.free(message);
            try text.addFinding(gpa, findings, edge.from, message);
        }
    }

    if (try hasCycle(gpa, roots, edges.items)) {
        try text.addFinding(gpa, findings, "config/root.list", "package dependency graph contains a cycle");
    }
}

fn collectPathDeps(
    io: Io,
    root: Dir,
    gpa: Allocator,
    pkg: []const u8,
    zon_path: []const u8,
    edges: *std.ArrayList(policy.Edge),
    findings: *std.ArrayList(text.Finding),
) !void {
    const source = try fs.readFileAllocZ(io, root, zon_path, gpa);
    defer gpa.free(source);
    var tree = try std.zig.Ast.parse(gpa, source, .{ .mode = .zon });
    defer tree.deinit(gpa);
    if (tree.errors.len > 0) {
        try text.addFinding(gpa, findings, zon_path, "zon parse failed");
        return;
    }
    const root_node = tree.rootDecls()[0];
    var buf: [2]std.zig.Ast.Node.Index = undefined;
    const struct_init = tree.fullStructInit(&buf, root_node) orelse return;
    for (struct_init.ast.fields) |field| {
        const name = fieldName(tree, field);
        if (!std.mem.eql(u8, name, "dependencies")) continue;
        var dep_buf: [2]std.zig.Ast.Node.Index = undefined;
        const deps = tree.fullStructInit(&dep_buf, field) orelse continue;
        for (deps.ast.fields) |dep_field| {
            if (try dependencyPath(tree, dep_field)) |rel| {
                const resolved = try resolveDep(gpa, pkg, rel);
                defer gpa.free(resolved);
                try appendEdge(gpa, edges, pkg, resolved);
            }
        }
    }
}

fn fieldName(tree: std.zig.Ast, field_init: std.zig.Ast.Node.Index) []const u8 {
    const first = tree.firstToken(field_init);
    if (first < 2) return "";
    return tree.tokenSlice(first - 2);
}

fn dependencyPath(tree: std.zig.Ast, dep_field: std.zig.Ast.Node.Index) !?[]const u8 {
    var buf: [2]std.zig.Ast.Node.Index = undefined;
    const struct_init = tree.fullStructInit(&buf, dep_field) orelse return null;
    for (struct_init.ast.fields) |field| {
        if (!std.mem.eql(u8, fieldName(tree, field), "path")) continue;
        const slice = tree.tokenSlice(tree.nodeMainToken(field));
        return unquote(slice);
    }
    return null;
}

fn unquote(slice: []const u8) []const u8 {
    if (slice.len >= 2 and slice[0] == '"' and slice[slice.len - 1] == '"') {
        return slice[1 .. slice.len - 1];
    }
    return slice;
}

fn resolveDep(gpa: Allocator, pkg: []const u8, rel: []const u8) ![]u8 {
    const joined = try fs.join(gpa, &.{ pkg, rel });
    defer gpa.free(joined);
    return normalizeRel(gpa, joined);
}

fn normalizeRel(gpa: Allocator, path: []const u8) ![]u8 {
    var parts: std.ArrayList([]const u8) = .empty;
    defer parts.deinit(gpa);
    var it = std.mem.splitScalar(u8, path, '/');
    while (it.next()) |part| {
        if (part.len == 0 or std.mem.eql(u8, part, ".")) continue;
        if (std.mem.eql(u8, part, "..")) {
            if (parts.items.len > 0) _ = parts.pop();
            continue;
        }
        try parts.append(gpa, part);
    }
    if (parts.items.len == 0) return gpa.dupe(u8, "");
    return std.Io.Dir.path.join(gpa, parts.items);
}

fn appendEdge(gpa: Allocator, edges: *std.ArrayList(policy.Edge), from: []const u8, to: []const u8) !void {
    for (edges.items) |edge| {
        if (std.mem.eql(u8, edge.from, from) and std.mem.eql(u8, edge.to, to)) return;
    }
    try edges.append(gpa, .{
        .from = try gpa.dupe(u8, from),
        .to = try gpa.dupe(u8, to),
    });
}

fn collectModuleNames(
    io: Io,
    root: Dir,
    gpa: Allocator,
    pol: policy.Policy,
    modules: *std.ArrayList(ModuleName),
) !void {
    for (pol.recognized_roots) |pkg| {
        const hyphen_name = try hyphenToUnderscore(gpa, std.Io.Dir.path.basename(pkg));
        try modules.append(gpa, .{ .name = hyphen_name, .root = pkg });
        const zon_path = try fs.join(gpa, &.{ pkg, "build.zig.zon" });
        defer gpa.free(zon_path);
        if (!fs.exists(io, root, zon_path)) continue;
        if (try zonPackageName(io, root, gpa, zon_path)) |zon_name| {
            if (!std.mem.eql(u8, zon_name, hyphen_name)) {
                try modules.append(gpa, .{ .name = zon_name, .root = pkg });
            } else {
                gpa.free(zon_name);
            }
        }
        const basename = std.Io.Dir.path.basename(pkg);
        if (!std.mem.eql(u8, basename, hyphen_name)) {
            try modules.append(gpa, .{ .name = try gpa.dupe(u8, basename), .root = pkg });
        }
    }
}

fn hyphenToUnderscore(gpa: Allocator, name: []const u8) ![]u8 {
    const out = try gpa.dupe(u8, name);
    for (out) |*c| {
        if (c.* == '-') c.* = '_';
    }
    return out;
}

fn zonPackageName(io: Io, root: Dir, gpa: Allocator, zon_path: []const u8) !?[]u8 {
    const source = try fs.readFileAlloc(io, root, zon_path, gpa);
    defer gpa.free(source);
    const needle = ".name = .";
    const idx = std.mem.indexOf(u8, source, needle) orelse return null;
    const rest = source[idx + needle.len ..];
    var end: usize = 0;
    while (end < rest.len and (std.ascii.isAlphanumeric(rest[end]) or rest[end] == '_')) end += 1;
    if (end == 0) return null;
    return try gpa.dupe(u8, rest[0..end]);
}

fn collectSourceEdges(
    io: Io,
    repo: Dir,
    gpa: Allocator,
    pkg: []const u8,
    pol: policy.Policy,
    modules: []const ModuleName,
    edges: *std.ArrayList(policy.Edge),
    findings: *std.ArrayList(text.Finding),
) !void {
    var pkg_dir = repo.openDir(io, pkg, .{ .iterate = true }) catch return;
    defer pkg_dir.close(io);
    var walker = try pkg_dir.walk(gpa);
    defer walker.deinit();
    while (try walker.next(io)) |entry| {
        if (fs.shouldSkipName(entry.basename)) {
            if (entry.kind == .directory) walker.leave(io);
            continue;
        }
        if (entry.kind != .file) continue;
        if (!std.mem.endsWith(u8, entry.path, ".zig")) continue;
        const repo_path = try fs.join(gpa, &.{ pkg, entry.path });
        defer gpa.free(repo_path);
        try collectFileEdges(io, repo, gpa, pkg, repo_path, entry.path, pol, modules, edges, findings);
    }
}

fn collectFileEdges(
    io: Io,
    repo: Dir,
    gpa: Allocator,
    pkg: []const u8,
    repo_path: []const u8,
    pkg_rel: []const u8,
    pol: policy.Policy,
    modules: []const ModuleName,
    edges: *std.ArrayList(policy.Edge),
    findings: *std.ArrayList(text.Finding),
) !void {
    const source = try fs.readFileAllocZ(io, repo, repo_path, gpa);
    defer gpa.free(source);
    var tree = try std.zig.Ast.parse(gpa, source, .{});
    defer tree.deinit(gpa);
    if (tree.errors.len > 0) {
        try text.addFinding(gpa, findings, repo_path, "zig parse failed");
        return;
    }

    const file_dir = std.Io.Dir.path.dirname(repo_path) orelse pkg;
    const is_build = std.mem.eql(u8, std.Io.Dir.path.basename(pkg_rel), "build.zig");

    var node_index: u32 = 0;
    while (node_index < tree.nodes.len) : (node_index += 1) {
        const node: std.zig.Ast.Node.Index = @fromBackingInt(@intCast(node_index));
        var buf: [2]std.zig.Ast.Node.Index = undefined;
        const params = tree.builtinCallParams(&buf, node) orelse continue;
        const builtin = tree.tokenSlice(tree.nodeMainToken(node));
        if (!std.mem.eql(u8, builtin, "@import")) continue;
        if (params.len != 1) continue;
        const arg = params[0];
        if (tree.nodeTag(arg) != .string_literal) continue;
        const imported = unquote(tree.tokenSlice(tree.nodeMainToken(arg)));
        if (isBuiltinModule(imported)) continue;
        if (isPathImport(imported)) {
            const resolved = try resolveDep(gpa, file_dir, imported);
            defer gpa.free(resolved);
            if (owningRoot(pol.recognized_roots, resolved)) |other| {
                if (!std.mem.eql(u8, other, pkg)) try appendEdge(gpa, edges, pkg, other);
            }
            continue;
        }
        if (moduleRoot(modules, imported)) |other| {
            if (!std.mem.eql(u8, other, pkg)) try appendEdge(gpa, edges, pkg, other);
        }
    }

    if (!is_build) return;
    var token_index: std.zig.Ast.TokenIndex = 0;
    while (token_index < tree.tokens.len) : (token_index += 1) {
        if (tree.tokenTag(token_index) != .string_literal) continue;
        const literal = unquote(tree.tokenSlice(token_index));
        if (std.mem.indexOfScalar(u8, literal, '/') == null and !std.mem.startsWith(u8, literal, "..")) continue;
        const resolved = try resolveDep(gpa, pkg, literal);
        defer gpa.free(resolved);
        if (owningRoot(pol.recognized_roots, resolved)) |other| {
            if (!std.mem.eql(u8, other, pkg)) try appendEdge(gpa, edges, pkg, other);
        }
    }
}

fn isBuiltinModule(name: []const u8) bool {
    return std.mem.eql(u8, name, "std") or
        std.mem.eql(u8, name, "builtin") or
        std.mem.eql(u8, name, "root");
}

fn isPathImport(name: []const u8) bool {
    return std.mem.endsWith(u8, name, ".zig") or std.mem.indexOfScalar(u8, name, '/') != null;
}

fn moduleRoot(modules: []const ModuleName, name: []const u8) ?[]const u8 {
    for (modules) |module| {
        if (std.mem.eql(u8, module.name, name)) return module.root;
    }
    return null;
}

fn owningRoot(roots: []const []const u8, path: []const u8) ?[]const u8 {
    var matched: ?[]const u8 = null;
    for (roots) |root| {
        if (std.mem.eql(u8, path, root) or
            (path.len > root.len and std.mem.startsWith(u8, path, root) and path[root.len] == '/'))
        {
            if (matched == null or root.len > matched.?.len) matched = root;
        }
    }
    return matched;
}

fn edgeAllowed(pol: policy.Policy, edge: policy.Edge) bool {
    for (pol.allowed_edges) |allowed| {
        if (std.mem.eql(u8, allowed.from, edge.from) and std.mem.eql(u8, allowed.to, edge.to)) return true;
    }
    return false;
}

fn hasCycle(gpa: Allocator, roots: [][]const u8, edges: []const policy.Edge) !bool {
    var remaining = try gpa.alloc(usize, roots.len);
    defer gpa.free(remaining);
    @memset(remaining, 0);
    for (edges) |edge| {
        if (indexOfRoot(roots, edge.from) == null or indexOfRoot(roots, edge.to) == null) continue;
        if (indexOfRoot(roots, edge.to)) |idx| remaining[idx] += 1;
    }
    var progressed = true;
    var seen: usize = 0;
    while (progressed) {
        progressed = false;
        for (roots, 0..) |root_name, i| {
            if (remaining[i] == std.math.maxInt(usize)) continue;
            if (remaining[i] != 0) continue;
            remaining[i] = std.math.maxInt(usize);
            seen += 1;
            progressed = true;
            for (edges) |edge| {
                if (!std.mem.eql(u8, edge.from, root_name)) continue;
                if (indexOfRoot(roots, edge.to)) |idx| {
                    if (remaining[idx] != std.math.maxInt(usize) and remaining[idx] > 0) remaining[idx] -= 1;
                }
            }
        }
    }
    return seen != roots.len;
}

fn indexOfRoot(roots: [][]const u8, name: []const u8) ?usize {
    for (roots, 0..) |root, i| {
        if (std.mem.eql(u8, root, name)) return i;
    }
    return null;
}

pub fn checkDuplicates(
    io: Io,
    root: Dir,
    gpa: Allocator,
    roots: [][]const u8,
    findings: *std.ArrayList(text.Finding),
) !void {
    for (roots) |pkg| {
        try checkRootDuplicates(io, root, gpa, pkg, findings);
    }
}

fn checkRootDuplicates(
    io: Io,
    repo: Dir,
    gpa: Allocator,
    pkg: []const u8,
    findings: *std.ArrayList(text.Finding),
) !void {
    var pkg_dir = repo.openDir(io, pkg, .{ .iterate = true }) catch return;
    defer pkg_dir.close(io);

    var groups = std.StringHashMap(std.ArrayList([]const u8)).init(gpa);
    defer {
        var it = groups.iterator();
        while (it.next()) |entry| {
            gpa.free(entry.key_ptr.*);
            for (entry.value_ptr.items) |path| gpa.free(path);
            entry.value_ptr.deinit(gpa);
        }
        groups.deinit();
    }

    var walker = try pkg_dir.walk(gpa);
    defer walker.deinit();
    while (try walker.next(io)) |entry| {
        if (fs.shouldSkipName(entry.basename)) {
            if (entry.kind == .directory) walker.leave(io);
            continue;
        }
        if (entry.kind != .file) continue;
        const bytes = fs.readFileAlloc(io, pkg_dir, entry.path, gpa) catch continue;
        defer gpa.free(bytes);
        if (bytes.len < 64) continue;
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
        const key = try std.fmt.allocPrint(gpa, "{x}", .{digest});
        const gop = try groups.getOrPut(key);
        if (!gop.found_existing) {
            gop.value_ptr.* = .empty;
        } else {
            gpa.free(key);
        }
        try gop.value_ptr.append(gpa, try gpa.dupe(u8, entry.path));
    }

    var it = groups.iterator();
    while (it.next()) |entry| {
        if (entry.value_ptr.items.len < 2) continue;
        const target_dir = try lowestCommonDir(gpa, entry.value_ptr.items);
        defer gpa.free(target_dir);
        const extract = try shouldExtract(io, pkg_dir, gpa, target_dir, entry.value_ptr.items, true);
        if (extract) {
            const path = try fs.join(gpa, &.{ pkg, entry.value_ptr.items[0] });
            defer gpa.free(path);
            try text.addFinding(gpa, findings, path, "duplicate files should be extracted under the cost rule");
        }
    }
}

fn lowestCommonDir(gpa: Allocator, paths: []const []const u8) ![]u8 {
    var prefix = try gpa.dupe(u8, std.Io.Dir.path.dirname(paths[0]) orelse "");
    errdefer gpa.free(prefix);
    for (paths[1..]) |path| {
        const dir = std.Io.Dir.path.dirname(path) orelse "";
        var i: usize = 0;
        while (i < prefix.len and i < dir.len and prefix[i] == dir[i]) : (i += 1) {}
        while (i > 0 and prefix[i - 1] != '/') i -= 1;
        prefix = try gpa.realloc(prefix, i);
    }
    return prefix;
}

pub fn shouldExtract(
    io: Io,
    root: Dir,
    gpa: Allocator,
    target_dir_rel: []const u8,
    sources: []const []const u8,
    added: bool,
) !bool {
    if (sources.len <= 1) return false;
    var unique: std.ArrayList([]const u8) = .empty;
    defer unique.deinit(gpa);
    for (sources) |source| {
        var seen = false;
        for (unique.items) |item| {
            if (std.mem.eql(u8, item, source)) seen = true;
        }
        if (!seen) try unique.append(gpa, source);
    }
    if (unique.items.len <= 1) return false;

    const lookup = try pathCost(gpa, target_dir_rel, unique.items);
    const shift: u6 = @intCast(@min(unique.items.len - 1, 63));
    const benefit = @as(u64, 1) << shift;
    const traversal = try structureCost(io, root, gpa, target_dir_rel, added);
    const left = lookup + traversal;
    return left < benefit;
}

fn pathCost(gpa: Allocator, target_dir: []const u8, sources: []const []const u8) !u64 {
    const target_parts = try splitParts(gpa, target_dir);
    defer freeParts(gpa, target_parts);
    var total: u64 = 0;
    for (sources) |source| {
        const source_dir = std.Io.Dir.path.dirname(source) orelse "";
        const source_parts = try splitParts(gpa, source_dir);
        defer freeParts(gpa, source_parts);
        const common = commonPrefix(target_parts, source_parts);
        const up = target_parts.len - common;
        const down = source_parts.len - common;
        if (up > max_parent_steps) return std.math.maxInt(u64);
        const exponent: u32 = if (up == 0) @intCast(down) else @intCast((@as(u32, 1) << @intCast(up)) + down);
        if (exponent >= 63) return std.math.maxInt(u64);
        total +|= @as(u64, 1) << @intCast(exponent);
    }
    return total;
}

fn structureCost(io: Io, root: Dir, gpa: Allocator, target_dir: []const u8, added: bool) !u64 {
    var total: u64 = 1;
    var current = try gpa.dupe(u8, target_dir);
    defer gpa.free(current);
    while (true) {
        const count = try visibleCount(io, root, current, added and std.mem.eql(u8, current, target_dir));
        total *|= count;
        if (current.len == 0) break;
        const parent = std.Io.Dir.path.dirname(current) orelse "";
        const next = try gpa.dupe(u8, parent);
        gpa.free(current);
        current = next;
    }
    return total;
}

fn visibleCount(io: Io, root: Dir, rel: []const u8, added: bool) !u64 {
    var dir = if (rel.len == 0)
        root
    else
        root.openDir(io, rel, .{ .iterate = true }) catch return 1;
    defer if (rel.len != 0) dir.close(io);
    var it = dir.iterate();
    var count: u64 = 0;
    while (try it.next(io)) |entry| {
        if (fs.isHidden(entry.name)) continue;
        count += 1;
    }
    if (added) count += 1;
    if (count == 0) count = 1;
    return count;
}

fn splitParts(gpa: Allocator, path: []const u8) ![][]const u8 {
    var parts: std.ArrayList([]const u8) = .empty;
    errdefer parts.deinit(gpa);
    if (path.len == 0) return parts.toOwnedSlice(gpa);
    var it = std.mem.splitScalar(u8, path, '/');
    while (it.next()) |part| {
        if (part.len == 0) continue;
        try parts.append(gpa, part);
    }
    return parts.toOwnedSlice(gpa);
}

fn freeParts(gpa: Allocator, parts: [][]const u8) void {
    gpa.free(parts);
}

fn commonPrefix(a: [][]const u8, b: [][]const u8) usize {
    var i: usize = 0;
    while (i < a.len and i < b.len and std.mem.eql(u8, a[i], b[i])) : (i += 1) {}
    return i;
}

test "duplicate extraction rejects a single source" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "only.zig", .data = "const x = 1;\n" });
    const sources = [_][]const u8{"only.zig"};
    const result = try shouldExtract(io, tmp.dir, std.testing.allocator, "", &sources, true);
    try std.testing.expect(!result);
}

test "path cost for siblings is small" {
    const sources = [_][]const u8{ "a/one.zig", "a/two.zig" };
    const cost = try pathCost(std.testing.allocator, "a", &sources);
    try std.testing.expect(cost >= 2);
}

test "cycle detection on a two node loop" {
    var roots = [_][]const u8{ "a", "b" };
    const edges = [_]policy.Edge{
        .{ .from = "a", .to = "b" },
        .{ .from = "b", .to = "a" },
    };
    try std.testing.expect(try hasCycle(std.testing.allocator, &roots, &edges));
}

test "allowed dag has no cycle" {
    var roots = [_][]const u8{ "apps/qq-bot", "packages/qq-api" };
    const edges = [_]policy.Edge{
        .{ .from = "apps/qq-bot", .to = "packages/qq-api" },
    };
    try std.testing.expect(!try hasCycle(std.testing.allocator, &roots, &edges));
}

test "checkDag reports a forbidden leaf-to-leaf zon edge" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try writeLeafPackage(io, tmp.dir, "packages/qq-api",
        \\.{
        \\    .name = .qq_api,
        \\    .dependencies = .{
        \\        .deepseek = .{ .path = "../deepseek" },
        \\    },
        \\}
        \\
    , "pub const package_name = \"qq-api\";\n");
    try writeLeafPackage(io, tmp.dir, "packages/deepseek",
        \\.{
        \\    .name = .deepseek,
        \\    .dependencies = .{},
        \\}
        \\
    , "pub const package_name = \"deepseek\";\n");

    var roots = [_][]const u8{ "packages/qq-api", "packages/deepseek" };
    const recognized = [_][]const u8{ "packages/qq-api", "packages/deepseek" };
    const pol = testPolicy(&recognized, &.{});
    var findings: std.ArrayList(text.Finding) = .empty;
    defer freeTestFindings(gpa, &findings);
    try checkDag(io, tmp.dir, gpa, &roots, pol, &findings);
    try std.testing.expect(hasFinding(findings.items, "disallowed dependency edge to packages/deepseek"));
}

test "checkDag reports a leaf path import across packages" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try writeLeafPackage(io, tmp.dir, "packages/qq-api",
        \\.{
        \\    .name = .qq_api,
        \\    .dependencies = .{},
        \\}
        \\
    ,
        \\const other = @import("../../deepseek/src/root.zig");
        \\pub const package_name = other.package_name;
        \\
    );
    try writeLeafPackage(io, tmp.dir, "packages/deepseek",
        \\.{
        \\    .name = .deepseek,
        \\    .dependencies = .{},
        \\}
        \\
    , "pub const package_name = \"deepseek\";\n");

    var roots = [_][]const u8{ "packages/qq-api", "packages/deepseek" };
    const recognized = [_][]const u8{ "packages/qq-api", "packages/deepseek" };
    const pol = testPolicy(&recognized, &.{});
    var findings: std.ArrayList(text.Finding) = .empty;
    defer freeTestFindings(gpa, &findings);
    try checkDag(io, tmp.dir, gpa, &roots, pol, &findings);
    try std.testing.expect(hasFinding(findings.items, "disallowed dependency edge to packages/deepseek"));
}

fn testPolicy(recognized: []const []const u8, edges: []const policy.Edge) policy.Policy {
    return .{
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
        .runtime_copy_roots = &.{},
        .recognized_roots = recognized,
        .allowed_edges = edges,
    };
}

fn writeLeafPackage(io: Io, dir: Dir, pkg: []const u8, zon: []const u8, root_zig: []const u8) !void {
    const src = try fs.join(std.testing.allocator, &.{ pkg, "src" });
    defer std.testing.allocator.free(src);
    try dir.createDirPath(io, src);
    const zon_path = try fs.join(std.testing.allocator, &.{ pkg, "build.zig.zon" });
    defer std.testing.allocator.free(zon_path);
    try dir.writeFile(io, .{ .sub_path = zon_path, .data = zon });
    const root_path = try fs.join(std.testing.allocator, &.{ pkg, "src/root.zig" });
    defer std.testing.allocator.free(root_path);
    try dir.writeFile(io, .{ .sub_path = root_path, .data = root_zig });
}

fn hasFinding(findings: []const text.Finding, needle: []const u8) bool {
    for (findings) |finding| {
        if (std.mem.indexOf(u8, finding.message, needle) != null) return true;
    }
    return false;
}

fn freeTestFindings(gpa: Allocator, findings: *std.ArrayList(text.Finding)) void {
    for (findings.items) |finding| {
        gpa.free(finding.path);
        gpa.free(finding.message);
    }
    findings.deinit(gpa);
}
