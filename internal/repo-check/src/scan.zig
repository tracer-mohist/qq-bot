const std = @import("std");
const Io = std.Io;
const Dir = Io.Dir;
const Allocator = std.mem.Allocator;
const fs = @import("fs.zig");
const policy = @import("policy.zig");
const text = @import("text.zig");

const forbidden_names = [_][]const u8{
    "ADR",
    "DECISIONS.md",
    "HISTORY.md",
    "NOTES.md",
};

const forbidden_dirs = [_][]const u8{
    "build",
    "dist",
    "out",
    "coverage",
    "target",
};

pub fn checkSecrets(io: Io, root: Dir, gpa: Allocator, findings: *std.ArrayList(text.Finding)) !void {
    var walker = try root.walk(gpa);
    defer walker.deinit();
    while (try walker.next(io)) |entry| {
        if (fs.shouldSkipName(entry.basename)) {
            if (entry.kind == .directory) walker.leave(io);
            continue;
        }
        if (entry.kind != .file) continue;
        if (!fs.isTextPath(entry.path) and !std.mem.endsWith(u8, entry.path, ".env")) continue;
        const bytes = fs.readFileAlloc(io, root, entry.path, gpa) catch continue;
        defer gpa.free(bytes);
        if (containsSecret(bytes)) |kind| {
            const message = try std.fmt.allocPrint(gpa, "secret pattern matched [{s}]", .{kind});
            defer gpa.free(message);
            try text.addFinding(gpa, findings, entry.path, message);
        }
    }
}

pub fn containsSecret(bytes: []const u8) ?[]const u8 {
    if (hasPemPrivateKey(bytes)) return "private-key";
    if (hasPrefixedToken(bytes, "sk-", 20)) return "deepseek-key";
    if (hasPrefixedToken(bytes, "ghp_", 20)) return "github-token";
    if (hasPrefixedToken(bytes, "AKIA", 16)) return "cloud-access-key";
    if (assignedSecret(bytes, "app_secret") or assignedSecret(bytes, "AppSecret") or assignedSecret(bytes, "APP_SECRET")) {
        return "qq-app-secret";
    }
    return null;
}

fn hasPemPrivateKey(bytes: []const u8) bool {
    var lines = std.mem.splitScalar(u8, bytes, '\n');
    var in_block = false;
    var body_lines: usize = 0;
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (!in_block) {
            if (std.mem.startsWith(u8, line, "-----BEGIN") and std.mem.indexOf(u8, line, "PRIVATE KEY-----") != null) {
                in_block = true;
            }
            continue;
        }
        if (std.mem.startsWith(u8, line, "-----END") and std.mem.indexOf(u8, line, "PRIVATE KEY-----") != null) {
            return body_lines > 0;
        }
        if (line.len > 0) body_lines += 1;
    }
    return false;
}

fn hasPrefixedToken(bytes: []const u8, prefix: []const u8, min_len: usize) bool {
    var start: usize = 0;
    while (std.mem.indexOfPos(u8, bytes, start, prefix)) |idx| {
        var end = idx + prefix.len;
        while (end < bytes.len and isTokenChar(bytes[end])) end += 1;
        if (end - idx >= prefix.len + min_len) return true;
        start = idx + prefix.len;
    }
    return false;
}

fn isTokenChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c == '-';
}

fn assignedSecret(bytes: []const u8, key: []const u8) bool {
    var start: usize = 0;
    while (std.mem.indexOfPos(u8, bytes, start, key)) |idx| {
        var i = idx + key.len;
        while (i < bytes.len and (bytes[i] == ' ' or bytes[i] == '\t')) i += 1;
        if (i < bytes.len and (bytes[i] == '=' or bytes[i] == ':')) {
            i += 1;
            while (i < bytes.len and (bytes[i] == ' ' or bytes[i] == '\t' or bytes[i] == '"' or bytes[i] == '\'')) i += 1;
            var end = i;
            while (end < bytes.len and isTokenChar(bytes[end])) end += 1;
            if (end - i >= 8) return true;
        }
        start = idx + key.len;
    }
    return false;
}

pub fn checkLayout(
    io: Io,
    root: Dir,
    gpa: Allocator,
    roots: [][]const u8,
    pol: policy.Policy,
    findings: *std.ArrayList(text.Finding),
) !void {
    try checkForbidden(io, root, gpa, pol, findings);
    try checkRootAllow(io, root, gpa, pol, findings);
    try checkRepoFanout(io, root, gpa, pol, findings);
    for (roots) |pkg| {
        try checkPackageRoot(io, root, gpa, pkg, pol, findings);
    }
    try checkAgents(io, root, gpa, findings);
}

fn checkForbidden(io: Io, root: Dir, gpa: Allocator, pol: policy.Policy, findings: *std.ArrayList(text.Finding)) !void {
    var walker = try root.walk(gpa);
    defer walker.deinit();
    while (try walker.next(io)) |entry| {
        if (fs.shouldSkipName(entry.basename)) {
            if (entry.kind == .directory) walker.leave(io);
            continue;
        }
        for (forbidden_names) |name| {
            if (std.mem.eql(u8, entry.basename, name)) {
                try text.addFinding(gpa, findings, entry.path, "forbidden history or decision file");
            }
        }
        if (entry.kind == .directory) {
            for (forbidden_dirs) |name| {
                if (std.mem.eql(u8, entry.basename, name)) {
                    try text.addFinding(gpa, findings, entry.path, "forbidden generated-output directory name");
                }
            }
            if (policy.contains(pol.forbidden_dir_names, entry.basename)) {
                try text.addFinding(gpa, findings, entry.path, "forbidden dumping-ground directory name");
            }
        }
    }
}

fn checkRootAllow(
    io: Io,
    root: Dir,
    gpa: Allocator,
    pol: policy.Policy,
    findings: *std.ArrayList(text.Finding),
) !void {
    if (pol.root_visible_allow.len == 0) return;
    var it = root.iterate();
    while (try it.next(io)) |entry| {
        if (!pol.count_hidden and fs.isHidden(entry.name)) continue;
        if (policy.contains(pol.root_visible_allow, entry.name)) continue;
        const message = try std.fmt.allocPrint(gpa, "root entry {s} is not on the root allow-list", .{entry.name});
        defer gpa.free(message);
        try text.addFinding(gpa, findings, entry.name, message);
    }
}

fn checkRepoFanout(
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
        if (entry.kind != .directory) continue;
        if (std.mem.eql(u8, entry.path, ".agents")) continue;
        var dir = root.openDir(io, entry.path, .{ .iterate = true }) catch {
            try text.addFinding(gpa, findings, entry.path, "directory could not be opened");
            continue;
        };
        defer dir.close(io);
        try checkFanout(io, dir, gpa, entry.path, pol, findings);
    }
}

fn checkPackageRoot(
    io: Io,
    repo: Dir,
    gpa: Allocator,
    pkg: []const u8,
    pol: policy.Policy,
    findings: *std.ArrayList(text.Finding),
) !void {
    var dir = repo.openDir(io, pkg, .{ .iterate = true }) catch {
        try text.addFinding(gpa, findings, pkg, "package root is missing");
        return;
    };
    defer dir.close(io);

    var walker = try dir.walk(gpa);
    defer walker.deinit();
    while (try walker.next(io)) |entry| {
        if (fs.shouldSkipName(entry.basename)) {
            if (entry.kind == .directory) walker.leave(io);
            continue;
        }
        if (entry.depth() > pol.max_depth) {
            const path = try fs.join(gpa, &.{ pkg, entry.path });
            defer gpa.free(path);
            try text.addFinding(gpa, findings, path, "path exceeds package depth limit");
        }
    }
}

fn checkFanout(
    io: Io,
    dir: Dir,
    gpa: Allocator,
    path: []const u8,
    pol: policy.Policy,
    findings: *std.ArrayList(text.Finding),
) !void {
    const count = try countEntries(io, dir, pol.count_hidden);
    if (count > pol.fanout_limit) {
        const message = try std.fmt.allocPrint(gpa, "directory fan-out {d} exceeds limit {d}", .{ count, pol.fanout_limit });
        defer gpa.free(message);
        try text.addFinding(gpa, findings, path, message);
        return;
    }
    if (count > pol.fanout_review) {
        const message = try std.fmt.allocPrint(gpa, "directory fan-out {d} exceeds review {d}", .{ count, pol.fanout_review });
        defer gpa.free(message);
        try text.addReview(gpa, findings, path, message);
    }
}

fn countEntries(io: Io, dir: Dir, count_hidden: bool) !u32 {
    var it = dir.iterate();
    var count: u32 = 0;
    while (try it.next(io)) |entry| {
        if (!count_hidden and fs.isHidden(entry.name)) continue;
        count += 1;
    }
    return count;
}

fn checkAgents(io: Io, root: Dir, gpa: Allocator, findings: *std.ArrayList(text.Finding)) !void {
    var agents = root.openDir(io, ".agents", .{ .iterate = true }) catch {
        try text.addFinding(gpa, findings, ".agents", "missing .agents directory");
        return;
    };
    defer agents.close(io);

    var it = agents.iterate();
    while (try it.next(io)) |entry| {
        const allowed = std.mem.eql(u8, entry.name, "AGENTS.md") or
            std.mem.eql(u8, entry.name, "rule") or
            std.mem.eql(u8, entry.name, "experience") or
            std.mem.eql(u8, entry.name, "skill");
        if (!allowed) {
            const path = try fs.join(gpa, &.{ ".agents", entry.name });
            defer gpa.free(path);
            try text.addFinding(gpa, findings, path, "unexpected .agents root entry");
        }
    }

    try checkCore(io, agents, gpa, "rule", 3, findings);
    try checkCore(io, agents, gpa, "experience", 3, findings);
    try checkCore(io, agents, gpa, "skill", 3, findings);
}

fn checkCore(
    io: Io,
    agents: Dir,
    gpa: Allocator,
    core: []const u8,
    depth: usize,
    findings: *std.ArrayList(text.Finding),
) !void {
    var dir = agents.openDir(io, core, .{ .iterate = true }) catch {
        const path = try fs.join(gpa, &.{ ".agents", core });
        defer gpa.free(path);
        try text.addFinding(gpa, findings, path, "missing core directory");
        return;
    };
    defer dir.close(io);
    try checkLevel(io, dir, gpa, core, 1, depth, findings);
}

fn checkLevel(
    io: Io,
    dir: Dir,
    gpa: Allocator,
    prefix: []const u8,
    level: usize,
    max_level: usize,
    findings: *std.ArrayList(text.Finding),
) !void {
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        const path = try fs.join(gpa, &.{ ".agents", prefix, entry.name });
        if (level < max_level) {
            if (entry.kind != .directory) {
                try text.addFinding(gpa, findings, path, "expected a directory at this agents level");
                gpa.free(path);
                continue;
            }
            if (!isKebab(entry.name) or wordCount(entry.name) < 1 or wordCount(entry.name) > 3) {
                try text.addFinding(gpa, findings, path, "directory name must be kebab-case with 1-3 words");
            }
            var child = try dir.openDir(io, entry.name, .{ .iterate = true });
            defer child.close(io);
            const next_prefix = try fs.join(gpa, &.{ prefix, entry.name });
            defer gpa.free(next_prefix);
            try checkLevel(io, child, gpa, next_prefix, level + 1, max_level, findings);
            gpa.free(path);
            continue;
        }

        if (std.mem.eql(u8, prefix[0..4], "rule") or std.mem.startsWith(u8, prefix, "rule/") or std.mem.startsWith(u8, prefix, "experience")) {
            if (entry.kind != .file) {
                try text.addFinding(gpa, findings, path, "expected a file at the agents leaf");
                gpa.free(path);
                continue;
            }
            if (!validLeafName(prefix, entry.name)) {
                try text.addFinding(gpa, findings, path, "invalid agents leaf file name");
                gpa.free(path);
            } else {
                gpa.free(path);
            }
            continue;
        }

        // skill leaf: directory containing SKILL.md
        if (entry.kind != .directory) {
            try text.addFinding(gpa, findings, path, "skill leaf must be a directory");
            gpa.free(path);
            continue;
        }
        var skill = try dir.openDir(io, entry.name, .{});
        defer skill.close(io);
        if (!fs.exists(io, skill, "SKILL.md")) {
            try text.addFinding(gpa, findings, path, "skill directory must contain SKILL.md");
        }
        gpa.free(path);
    }
}

fn validLeafName(prefix: []const u8, name: []const u8) bool {
    const stem = if (std.mem.endsWith(u8, name, ".rule.md"))
        name[0 .. name.len - ".rule.md".len]
    else if (std.mem.endsWith(u8, name, ".exp.md"))
        name[0 .. name.len - ".exp.md".len]
    else if (std.mem.endsWith(u8, name, ".ebnf"))
        name[0 .. name.len - ".ebnf".len]
    else
        return false;
    if (std.mem.startsWith(u8, prefix, "rule") and std.mem.endsWith(u8, name, ".exp.md")) return false;
    if (std.mem.startsWith(u8, prefix, "experience") and !std.mem.endsWith(u8, name, ".exp.md")) return false;
    return isKebab(stem) and wordCount(stem) >= 2 and wordCount(stem) <= 5;
}

fn isKebab(name: []const u8) bool {
    if (name.len == 0 or name[0] == '-' or name[name.len - 1] == '-') return false;
    for (name) |c| {
        if (!(std.ascii.isLower(c) or std.ascii.isDigit(c) or c == '-')) return false;
    }
    return std.mem.indexOf(u8, name, "--") == null;
}

fn wordCount(name: []const u8) usize {
    var count: usize = 1;
    for (name) |c| {
        if (c == '-') count += 1;
    }
    return count;
}

test "secret scanner reports kind without echoing values" {
    var buf: [128]u8 = undefined;
    const pem = try std.fmt.bufPrint(
        &buf,
        "{s}{s}\n{s}\n{s}{s}\n",
        .{ "-----BEGIN ", "PRIVATE KEY-----", "QUJDREVGRw==", "-----END ", "PRIVATE KEY-----" },
    );
    try std.testing.expectEqualStrings("private-key", containsSecret(pem).?);

    const clean = "no credentials here";
    try std.testing.expect(containsSecret(clean) == null);
}

test "secret scanner reports sk- tokens and APP_SECRET assignments" {
    var token_buf: [64]u8 = undefined;
    const token = try std.fmt.bufPrint(&token_buf, "{s}{s}", .{ "sk-", "abcdefghijklmnopqrstuvwx" });
    try std.testing.expectEqualStrings("deepseek-key", containsSecret(token).?);

    var assign_buf: [64]u8 = undefined;
    const assignment = try std.fmt.bufPrint(&assign_buf, "{s}={s}", .{ "QQ_BOT_APP_SECRET", "abcdefgh" });
    try std.testing.expectEqualStrings("qq-app-secret", containsSecret(assignment).?);

    const short = try std.fmt.bufPrint(&token_buf, "{s}{s}", .{ "sk-", "short" });
    try std.testing.expect(containsSecret(short) == null);
}

test "secret walk reports env files without echoing values" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var buf: [64]u8 = undefined;
    const assignment = try std.fmt.bufPrint(&buf, "{s}={s}\n", .{ "APP_SECRET", "abcdefgh" });
    try tmp.dir.writeFile(io, .{ .sub_path = ".env", .data = assignment });

    var findings: std.ArrayList(text.Finding) = .empty;
    defer {
        for (findings.items) |finding| {
            gpa.free(finding.path);
            gpa.free(finding.message);
        }
        findings.deinit(gpa);
    }
    try checkSecrets(io, tmp.dir, gpa, &findings);
    try std.testing.expectEqual(@as(usize, 1), findings.items.len);
    try std.testing.expect(std.mem.indexOf(u8, findings.items[0].message, "qq-app-secret") != null);
    try std.testing.expect(std.mem.indexOf(u8, findings.items[0].message, "abcdefgh") == null);
    try std.testing.expect(std.mem.indexOf(u8, findings.items[0].path, ".env") != null);
}

test "kebab helper" {
    try std.testing.expect(isKebab("toolchain-version"));
    try std.testing.expect(!isKebab("Bad_Name"));
}

test "fan-out review stays non-blocking and limit fails" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try writeNumberedFiles(io, tmp.dir, 8);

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
    defer freeScanFindings(gpa, &findings);
    try checkFanout(io, tmp.dir, gpa, "sample", pol, &findings);
    try std.testing.expectEqual(@as(usize, 1), findings.items.len);
    try std.testing.expect(findings.items[0].review);
    try std.testing.expect(std.mem.indexOf(u8, findings.items[0].message, "exceeds review 7") != null);
    try std.testing.expect(!text.hasBlocking(findings.items, false));

    try writeNumberedFiles(io, tmp.dir, 10);
    freeScanFindings(gpa, &findings);
    findings = .empty;
    try checkFanout(io, tmp.dir, gpa, "sample", pol, &findings);
    try std.testing.expectEqual(@as(usize, 1), findings.items.len);
    try std.testing.expect(!findings.items[0].review);
    try std.testing.expect(std.mem.indexOf(u8, findings.items[0].message, "exceeds limit 9") != null);
}

test "root allow-list rejects a new visible name" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "README.md", .data = "ok\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "extra.txt", .data = "no\n" });
    const allow = [_][]const u8{"README.md"};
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
        .root_visible_allow = &allow,
    };
    var findings: std.ArrayList(text.Finding) = .empty;
    defer freeScanFindings(gpa, &findings);
    try checkRootAllow(io, tmp.dir, gpa, pol, &findings);
    try std.testing.expectEqual(@as(usize, 1), findings.items.len);
    try std.testing.expect(std.mem.indexOf(u8, findings.items[0].message, "extra.txt") != null);
}

fn writeNumberedFiles(io: Io, dir: Dir, count: usize) !void {
    var i: usize = 0;
    while (i < count) : (i += 1) {
        var buf: [16]u8 = undefined;
        const name = try std.fmt.bufPrint(&buf, "f{d}.txt", .{i});
        try dir.writeFile(io, .{ .sub_path = name, .data = "x\n" });
    }
}

fn freeScanFindings(gpa: Allocator, findings: *std.ArrayList(text.Finding)) void {
    for (findings.items) |finding| {
        gpa.free(finding.path);
        gpa.free(finding.message);
    }
    findings.deinit(gpa);
}
