//! Local append-only segmented event log.
//!
//! Snapshots are periodic load images. The log is the source of truth after
//! the snapshot sequence. Replay never performs I/O effects.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

pub const Record = struct {
    seq: u64,
    kind: []u8,
    payload: []u8,
};

pub const Log = struct {
    allocator: Allocator,
    io: Io,
    dir_path: []u8,
    next_seq: u64 = 1,
    segment: u32 = 1,
    records_in_segment: u32 = 0,
    segment_limit: u32,

    pub fn open(allocator: Allocator, io: Io, dir_path: []const u8, segment_limit: u32) Allocator.Error!Log {
        return .{
            .allocator = allocator,
            .io = io,
            .dir_path = try allocator.dupe(u8, dir_path),
            .segment_limit = if (segment_limit == 0) 256 else segment_limit,
        };
    }

    pub fn deinit(self: *Log) void {
        self.allocator.free(self.dir_path);
        self.* = undefined;
    }

    pub fn append(self: *Log, kind: []const u8, payload: []const u8) !u64 {
        if (self.records_in_segment >= self.segment_limit) {
            self.segment += 1;
            self.records_in_segment = 0;
        }
        var cwd = Io.Dir.cwd();
        try cwd.createDirPath(self.io, self.dir_path);
        var dir = try cwd.openDir(self.io, self.dir_path, .{});
        defer dir.close(self.io);

        const name = try std.fmt.allocPrint(self.allocator, "seg-{d:0>4}.log", .{self.segment});
        defer self.allocator.free(name);
        const file = dir.openFile(self.io, name, .{ .mode = .read_write }) catch |err| switch (err) {
            error.FileNotFound => try dir.createFile(self.io, name, .{ .read = true }),
            else => |e| return e,
        };
        defer file.close(self.io);

        const seq = self.next_seq;
        const crc = crc32(kind, payload);
        const line = try std.fmt.allocPrint(self.allocator, "{d}|{s}|{s}|{x}\n", .{ seq, kind, payload, crc });
        defer self.allocator.free(line);
        const end = try file.length(self.io);
        try file.writePositionalAll(self.io, line, end);
        try file.sync(self.io);
        self.next_seq += 1;
        self.records_in_segment += 1;
        return seq;
    }

    pub fn replay(self: *Log, allocator: Allocator, comptime kind: []const u8, visitor: anytype) !void {
        var cwd = Io.Dir.cwd();
        var dir = cwd.openDir(self.io, self.dir_path, .{ .iterate = true }) catch |err| switch (err) {
            error.FileNotFound => return,
            else => |e| return e,
        };
        defer dir.close(self.io);
        var segment: u32 = 1;
        while (segment <= self.segment) : (segment += 1) {
            const name = try std.fmt.allocPrint(allocator, "seg-{d:0>4}.log", .{segment});
            defer allocator.free(name);
            const bytes = dir.readFileAlloc(self.io, name, allocator, .limited(4 * 1024 * 1024)) catch |err| switch (err) {
                error.FileNotFound => continue,
                else => |e| return e,
            };
            defer allocator.free(bytes);
            var lines = std.mem.splitScalar(u8, bytes, '\n');
            while (lines.next()) |line| {
                if (line.len == 0) continue;
                const first = std.mem.indexOfScalar(u8, line, '|') orelse continue;
                const second = std.mem.indexOfScalarPos(u8, line, first + 1, '|') orelse continue;
                const last = std.mem.lastIndexOfScalar(u8, line, '|') orelse continue;
                if (last <= second) continue;
                const rec_kind = line[first + 1 .. second];
                const payload = line[second + 1 .. last];
                if (!std.mem.eql(u8, rec_kind, kind)) continue;
                try visitor.visit(payload);
            }
        }
    }
};

pub fn crc32(kind: []const u8, payload: []const u8) u32 {
    var hasher = std.hash.Crc32.init();
    hasher.update(kind);
    hasher.update(payload);
    return hasher.final();
}

test "segmented log appends monotonic records" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_path = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer std.testing.allocator.free(dir_path);
    var log = try Log.open(std.testing.allocator, io, dir_path, 2);
    defer log.deinit();
    try std.testing.expectEqual(@as(u64, 1), try log.append("event", "a"));
    try std.testing.expectEqual(@as(u64, 2), try log.append("event", "b"));
    try std.testing.expectEqual(@as(u64, 3), try log.append("event", "c"));
    try std.testing.expectEqual(@as(u32, 2), log.segment);
}
