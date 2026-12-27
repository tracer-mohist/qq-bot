const std = @import("std");
const Io = std.Io;
const Dir = Io.Dir;
const Allocator = std.mem.Allocator;

pub const max_file_bytes: usize = 8 * 1024 * 1024;

pub fn readFileAlloc(io: Io, dir: Dir, sub_path: []const u8, gpa: Allocator) ![]u8 {
    return dir.readFileAlloc(io, sub_path, gpa, .limited(max_file_bytes));
}

pub fn readFileAllocZ(io: Io, dir: Dir, sub_path: []const u8, gpa: Allocator) ![:0]u8 {
    const bytes = try readFileAlloc(io, dir, sub_path, gpa);
    defer gpa.free(bytes);
    return gpa.dupeSentinel(u8, bytes, 0);
}

pub fn exists(io: Io, dir: Dir, sub_path: []const u8) bool {
    dir.access(io, sub_path, .{}) catch return false;
    return true;
}

pub fn isDir(io: Io, dir: Dir, sub_path: []const u8) bool {
    const stat = dir.statFile(io, sub_path, .{}) catch return false;
    return stat.kind == .directory;
}

pub fn shouldSkipName(name: []const u8) bool {
    return std.mem.eql(u8, name, ".git") or
        std.mem.eql(u8, name, ".zig-cache") or
        std.mem.eql(u8, name, "zig-cache") or
        std.mem.eql(u8, name, "zig-out");
}

pub fn isHidden(name: []const u8) bool {
    return name.len > 0 and name[0] == '.';
}

pub fn isTextPath(path: []const u8) bool {
    const ext = std.Io.Dir.path.extension(path);
    const names = [_][]const u8{
        ".zig",  ".zon",          ".md",            ".yml",       ".yaml", ".txt",
        ".list", ".editorconfig", ".gitattributes", ".gitignore", ".json", ".toml",
        ".ebnf",
    };
    if (std.mem.eql(u8, std.Io.Dir.path.basename(path), "LICENSE")) return true;
    if (std.mem.eql(u8, std.Io.Dir.path.basename(path), "pre-commit")) return true;
    if (std.mem.eql(u8, std.Io.Dir.path.basename(path), "commit-msg")) return true;
    if (std.mem.eql(u8, std.Io.Dir.path.basename(path), "pre-push")) return true;
    for (names) |name| {
        if (std.mem.eql(u8, ext, name)) return true;
    }
    return false;
}

pub fn join(gpa: Allocator, parts: []const []const u8) ![]u8 {
    return std.Io.Dir.path.join(gpa, parts);
}

test "skip cache directory names" {
    try std.testing.expect(shouldSkipName(".git"));
    try std.testing.expect(shouldSkipName("zig-out"));
    try std.testing.expect(!shouldSkipName("src"));
}

test "text path detection" {
    try std.testing.expect(isTextPath("src/main.zig"));
    try std.testing.expect(isTextPath("LICENSE"));
    try std.testing.expect(!isTextPath("logo.png"));
}
