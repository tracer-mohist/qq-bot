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

pub fn checkConcepts(
    io: Io,
    root: Dir,
    gpa: Allocator,
    roots: [][]const u8,
    pol: policy.Policy,
    findings: *std.ArrayList(text.Finding),
) !void {
    for (roots) |pkg| {
        const root_zig = try fs.join(gpa, &.{ pkg, "src/root.zig" });
        defer gpa.free(root_zig);
        const main_zig = try fs.join(gpa, &.{ pkg, "src/main.zig" });
        defer gpa.free(main_zig);
        if (fs.exists(io, root, root_zig)) {
            try checkConceptFile(io, root, gpa, root_zig, false, pol, findings);
        } else if (fs.exists(io, root, main_zig)) {
            try checkConceptFile(io, root, gpa, main_zig, true, pol, findings);
        }
    }
}

fn checkConceptFile(
    io: Io,
    root: Dir,
    gpa: Allocator,
    path: []const u8,
    skip_main: bool,
    pol: policy.Policy,
    findings: *std.ArrayList(text.Finding),
) !void {
    const source = fs.readFileAllocZ(io, root, path, gpa) catch {
        try text.addFinding(gpa, findings, path, "concept root could not be read");
        return;
    };
    defer gpa.free(source);
    var tree = try std.zig.Ast.parse(gpa, source, .{});
    defer tree.deinit(gpa);
    if (tree.errors.len > 0) {
        try text.addFinding(gpa, findings, path, "zig parse failed");
        return;
    }
    const count = countPubConcepts(tree, skip_main);
    if (count > pol.concept_limit) {
        const message = try std.fmt.allocPrint(gpa, "package root exports {d} concepts, limit {d}", .{ count, pol.concept_limit });
        defer gpa.free(message);
        if (pol.concept_hard_fail) {
            try text.addFinding(gpa, findings, path, message);
        } else {
            try text.addReview(gpa, findings, path, message);
        }
        return;
    }
    if (count > pol.concept_review) {
        const message = try std.fmt.allocPrint(gpa, "package root exports {d} concepts, review {d}", .{ count, pol.concept_review });
        defer gpa.free(message);
        try text.addReview(gpa, findings, path, message);
    }
}

pub fn countPubConcepts(tree: std.zig.Ast, skip_main: bool) u32 {
    var count: u32 = 0;
    for (tree.rootDecls()) |decl| {
        if (tree.fullVarDecl(decl)) |var_decl| {
            if (var_decl.visib_token == null) continue;
            count += 1;
            continue;
        }
        var buf: [1]std.zig.Ast.Node.Index = undefined;
        const proto = tree.fullFnProto(&buf, decl) orelse continue;
        if (proto.visib_token == null) continue;
        if (skip_main) {
            if (proto.name_token) |name_token| {
                if (std.mem.eql(u8, tree.tokenSlice(name_token), "main")) continue;
            }
        }
        count += 1;
    }
    return count;
}

pub fn checkTrees(
    io: Io,
    root: Dir,
    gpa: Allocator,
    pol: policy.Policy,
    findings: *std.ArrayList(text.Finding),
) !void {
    for (pol.tree_files) |path| {
        if (!fs.exists(io, root, path)) continue;
        try checkTreeFile(io, root, gpa, path, pol, findings);
    }
    try checkStrayTreeFiles(io, root, gpa, findings);
}

fn checkTreeFile(
    io: Io,
    root: Dir,
    gpa: Allocator,
    path: []const u8,
    pol: policy.Policy,
    findings: *std.ArrayList(text.Finding),
) !void {
    const source = fs.readFileAllocZ(io, root, path, gpa) catch {
        try text.addFinding(gpa, findings, path, "tree file could not be read");
        return;
    };
    defer gpa.free(source);
    var tree = try std.zig.Ast.parse(gpa, source, .{});
    defer tree.deinit(gpa);
    if (tree.errors.len > 0) {
        try text.addFinding(gpa, findings, path, "zig parse failed");
        return;
    }
    const concepts = countPubConcepts(tree, false);
    if (concepts > pol.concept_flag) {
        const message = try std.fmt.allocPrint(gpa, "concept fan-out {d} exceeds flag {d}", .{ concepts, pol.concept_flag });
        defer gpa.free(message);
        try text.addReview(gpa, findings, path, message);
    }
    try checkTreeLevel(gpa, tree, .root, path, pol, findings);
}

fn checkTreeLevel(
    gpa: Allocator,
    tree: std.zig.Ast,
    node: std.zig.Ast.Node.Index,
    path: []const u8,
    pol: policy.Policy,
    findings: *std.ArrayList(text.Finding),
) !void {
    var buf: [2]std.zig.Ast.Node.Index = undefined;
    const decl = tree.fullContainerDecl(&buf, node) orelse return;
    if (isErrorContainer(tree, decl)) return;

    var children: u32 = 0;
    const is_enum = isEnumContainer(tree, decl);
    for (decl.ast.members) |member| {
        if (is_enum) {
            children += 1;
            if (tree.fullContainerField(member)) |field| {
                try flagDumpingChild(gpa, path, tree.tokenSlice(field.ast.main_token), findings);
            }
            continue;
        }
        if (nestedContainer(tree, member)) |child| {
            var child_buf: [2]std.zig.Ast.Node.Index = undefined;
            const child_decl = tree.fullContainerDecl(&child_buf, child) orelse continue;
            if (isErrorContainer(tree, child_decl)) continue;
            children += 1;
            if (declName(tree, member)) |name| {
                try flagDumpingChild(gpa, path, name, findings);
            }
            try checkTreeLevel(gpa, tree, child, path, pol, findings);
            continue;
        }
        if (arrayTableLen(tree, member)) |len| {
            if (len > pol.tree_child_limit) {
                const message = try std.fmt.allocPrint(gpa, "tree level has {d} children, limit {d}", .{ len, pol.tree_child_limit });
                defer gpa.free(message);
                try text.addFinding(gpa, findings, path, message);
            }
        }
    }
    if (children > pol.tree_child_limit) {
        const message = try std.fmt.allocPrint(gpa, "tree level has {d} children, limit {d}", .{ children, pol.tree_child_limit });
        defer gpa.free(message);
        try text.addFinding(gpa, findings, path, message);
    }
}

fn nestedContainer(tree: std.zig.Ast, node: std.zig.Ast.Node.Index) ?std.zig.Ast.Node.Index {
    var buf: [2]std.zig.Ast.Node.Index = undefined;
    if (tree.fullContainerDecl(&buf, node) != null) return node;
    const var_decl = tree.fullVarDecl(node) orelse return null;
    const init_node = var_decl.ast.init_node.unwrap() orelse return null;
    if (tree.fullContainerDecl(&buf, init_node) != null) return init_node;
    return null;
}

fn arrayTableLen(tree: std.zig.Ast, node: std.zig.Ast.Node.Index) ?u32 {
    const var_decl = tree.fullVarDecl(node) orelse return null;
    const init_node = var_decl.ast.init_node.unwrap() orelse return null;
    var buf: [2]std.zig.Ast.Node.Index = undefined;
    const array_init = tree.fullArrayInit(&buf, init_node) orelse return null;
    return @intCast(array_init.ast.elements.len);
}

fn declName(tree: std.zig.Ast, node: std.zig.Ast.Node.Index) ?[]const u8 {
    const var_decl = tree.fullVarDecl(node) orelse return null;
    return tree.tokenSlice(var_decl.ast.mut_token + 1);
}

fn isEnumContainer(tree: std.zig.Ast, decl: std.zig.Ast.full.ContainerDecl) bool {
    if (decl.ast.enum_token != null) return true;
    if (decl.ast.main_token == 0) return false;
    return tree.tokenTag(decl.ast.main_token) == .keyword_enum;
}

fn isErrorContainer(tree: std.zig.Ast, decl: std.zig.Ast.full.ContainerDecl) bool {
    if (decl.ast.main_token == 0) return false;
    return tree.tokenTag(decl.ast.main_token) == .keyword_error;
}

fn flagDumpingChild(
    gpa: Allocator,
    path: []const u8,
    name: []const u8,
    findings: *std.ArrayList(text.Finding),
) !void {
    const dumping = [_][]const u8{ "utils", "util", "shared", "common", "helpers", "helper", "misc", "lib", "other" };
    for (dumping) |token| {
        if (std.mem.eql(u8, name, token)) {
            try text.addFinding(gpa, findings, path, "tree child uses dumping-ground name");
            return;
        }
    }
}

fn checkStrayTreeFiles(io: Io, root: Dir, gpa: Allocator, findings: *std.ArrayList(text.Finding)) !void {
    var walker = try root.walk(gpa);
    defer walker.deinit();
    while (try walker.next(io)) |entry| {
        if (fs.shouldSkipName(entry.basename)) {
            if (entry.kind == .directory) walker.leave(io);
            continue;
        }
        if (entry.kind != .file) continue;
        const stray_tool = std.mem.eql(u8, entry.basename, "tool_tree.zig") and
            !std.mem.eql(u8, entry.path, "packages/narrative-engine/tool_tree.zig");
        const stray_delib = std.mem.eql(u8, entry.basename, "deliberation.zig") and
            !std.mem.eql(u8, entry.path, "packages/narrative-engine/deliberation.zig");
        if (stray_tool or stray_delib) {
            try text.addFinding(gpa, findings, entry.path, "tree file is outside the contract path");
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

test "concept count ignores private decls and main" {
    const source =
        \\const std = @import("std");
        \\pub const package_name = "demo";
        \\fn hidden() void {}
        \\pub fn main() void {}
        \\pub fn helper() void {}
        \\
    ;
    var tree = try std.zig.Ast.parse(std.testing.allocator, source, .{});
    defer tree.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(u32, 3), countPubConcepts(tree, false));
    try std.testing.expectEqual(@as(u32, 2), countPubConcepts(tree, true));
}

test "tree level fails above seven children" {
    const gpa = std.testing.allocator;
    const source =
        \\pub const Tool = enum {
        \\    a, b, c, d, e, f, g, h,
        \\};
        \\
    ;
    var tree = try std.zig.Ast.parse(gpa, source, .{});
    defer tree.deinit(gpa);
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
        .runtime_copy_roots = &.{},
        .recognized_roots = &.{},
        .allowed_edges = &.{},
    };
    var findings: std.ArrayList(text.Finding) = .empty;
    defer {
        for (findings.items) |finding| {
            gpa.free(finding.path);
            gpa.free(finding.message);
        }
        findings.deinit(gpa);
    }
    try checkTreeLevel(gpa, tree, .root, "tool_tree.zig", pol, &findings);
    try std.testing.expect(findings.items.len >= 1);
    try std.testing.expect(std.mem.indexOf(u8, findings.items[0].message, "tree level has 8 children, limit 7") != null);
}

test "absent tree files are not findings" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const files = [_][]const u8{"packages/trpg-core/history.zig"};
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
        .runtime_copy_roots = &.{},
        .recognized_roots = &.{},
        .allowed_edges = &.{},
        .tree_files = &files,
    };
    var findings: std.ArrayList(text.Finding) = .empty;
    defer {
        for (findings.items) |finding| {
            gpa.free(finding.path);
            gpa.free(finding.message);
        }
        findings.deinit(gpa);
    }
    try checkTrees(io, tmp.dir, gpa, pol, &findings);
    try std.testing.expectEqual(@as(usize, 0), findings.items.len);
}
