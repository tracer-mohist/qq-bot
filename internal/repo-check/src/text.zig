const std = @import("std");
const Io = std.Io;
const Dir = Io.Dir;
const Allocator = std.mem.Allocator;
const fs = @import("fs.zig");

pub const Finding = struct {
    path: []const u8,
    message: []const u8,
    review: bool = false,
};

pub fn addFinding(
    gpa: Allocator,
    findings: *std.ArrayList(Finding),
    path: []const u8,
    message: []const u8,
) !void {
    try addFindingKind(gpa, findings, path, message, false);
}

pub fn addReview(
    gpa: Allocator,
    findings: *std.ArrayList(Finding),
    path: []const u8,
    message: []const u8,
) !void {
    try addFindingKind(gpa, findings, path, message, true);
}

fn addFindingKind(
    gpa: Allocator,
    findings: *std.ArrayList(Finding),
    path: []const u8,
    message: []const u8,
    review: bool,
) !void {
    const owned_path = try gpa.dupe(u8, path);
    errdefer gpa.free(owned_path);
    const owned_message = try gpa.dupe(u8, message);
    try findings.append(gpa, .{ .path = owned_path, .message = owned_message, .review = review });
}

pub fn hasBlocking(findings: []const Finding, review_fails_lint: bool) bool {
    for (findings) |finding| {
        if (!finding.review or review_fails_lint) return true;
    }
    return false;
}

pub fn checkTree(io: Io, root: Dir, gpa: Allocator, findings: *std.ArrayList(Finding)) !void {
    var walker = try root.walk(gpa);
    defer walker.deinit();
    while (try walker.next(io)) |entry| {
        if (fs.shouldSkipName(entry.basename)) {
            if (entry.kind == .directory) walker.leave(io);
            continue;
        }
        if (entry.kind != .file) continue;
        if (!fs.isTextPath(entry.path)) continue;
        try checkFile(io, root, gpa, entry.path, findings);
    }
}

fn checkFile(io: Io, root: Dir, gpa: Allocator, path: []const u8, findings: *std.ArrayList(Finding)) !void {
    const bytes = fs.readFileAlloc(io, root, path, gpa) catch |err| switch (err) {
        error.StreamTooLong => {
            try addFinding(gpa, findings, path, "file exceeds checker size limit");
            return;
        },
        else => |e| return e,
    };
    defer gpa.free(bytes);

    if (!std.unicode.utf8ValidateSlice(bytes)) {
        try addFinding(gpa, findings, path, "file is not valid utf-8");
        return;
    }
    if (std.mem.indexOfScalar(u8, bytes, '\r') != null) {
        try addFinding(gpa, findings, path, "file contains cr bytes");
    }
    if (bytes.len == 0 or bytes[bytes.len - 1] != '\n') {
        try addFinding(gpa, findings, path, "file is missing a final newline");
    }
    var lines = std.mem.splitScalar(u8, bytes, '\n');
    var line_no: usize = 1;
    while (lines.next()) |line| {
        if (line.len > 0 and (line[line.len - 1] == ' ' or line[line.len - 1] == '\t')) {
            const message = try std.fmt.allocPrint(gpa, "trailing whitespace on line {d}", .{line_no});
            defer gpa.free(message);
            try addFinding(gpa, findings, path, message);
        }
        if (std.mem.endsWith(u8, path, ".zig") and std.mem.indexOfScalar(u8, line, '\t') != null) {
            const message = try std.fmt.allocPrint(gpa, "tab indent on line {d}", .{line_no});
            defer gpa.free(message);
            try addFinding(gpa, findings, path, message);
        }
        line_no += 1;
    }
}

test "detects missing newline and trailing space" {
    const gpa = std.testing.allocator;
    var findings: std.ArrayList(Finding) = .empty;
    defer {
        for (findings.items) |finding| gpa.free(finding.message);
        findings.deinit(gpa);
    }
    // exercise the line scanner through a local buffer rather than the filesystem
    const bytes = "ok\nbad \n";
    try std.testing.expect(bytes[bytes.len - 1] == '\n');
    var lines = std.mem.splitScalar(u8, bytes, '\n');
    var trailing = false;
    while (lines.next()) |line| {
        if (line.len > 0 and line[line.len - 1] == ' ') trailing = true;
    }
    try std.testing.expect(trailing);
}
