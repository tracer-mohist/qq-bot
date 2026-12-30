//! Local append-only segmented event log.
//!
//! Snapshots are periodic load images. The log is the source of truth after
//! the snapshot sequence. Replay never performs I/O effects. After a durable
//! snapshot, sealed segments whose records are covered by every retained
//! snapshot can be removed. Recovery then starts at the first remaining
//! segment.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

pub const Record = struct {
    seq: u64,
    kind: []u8,
    payload: []u8,
};

pub const Error = error{CorruptLog} || Allocator.Error;

pub const Log = struct {
    allocator: Allocator,
    io: Io,
    dir_path: []u8,
    next_seq: u64 = 1,
    segment: u32 = 1,
    records_in_segment: u32 = 0,
    segment_limit: u32,

    pub fn open(allocator: Allocator, io: Io, dir_path: []const u8, segment_limit: u32) !Log {
        var log = Log{
            .allocator = allocator,
            .io = io,
            .dir_path = try allocator.dupe(u8, dir_path),
            .segment_limit = if (segment_limit == 0) 256 else segment_limit,
        };
        errdefer log.deinit();
        try log.recover();
        return log;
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
        const Filter = struct {
            inner: @TypeOf(visitor),
            pub fn visit(filter: *@This(), rec_kind: []const u8, payload: []const u8) !void {
                if (!std.mem.eql(u8, rec_kind, kind)) return;
                try filter.inner.visit(payload);
            }
        };
        var filter = Filter{ .inner = visitor };
        try self.replayAfter(allocator, 0, &filter);
    }

    pub fn replayAfter(self: *Log, allocator: Allocator, after_seq: u64, visitor: anytype) !void {
        var cwd = Io.Dir.cwd();
        var dir = cwd.openDir(self.io, self.dir_path, .{ .iterate = true }) catch |err| switch (err) {
            error.FileNotFound => return,
            else => |e| return e,
        };
        defer dir.close(self.io);
        var seen = false;
        var segment: u32 = 1;
        while (segment <= self.segment) : (segment += 1) {
            const name = try std.fmt.allocPrint(allocator, "seg-{d:0>4}.log", .{segment});
            defer allocator.free(name);
            const bytes = dir.readFileAlloc(self.io, name, allocator, .limited(4 * 1024 * 1024)) catch |err| switch (err) {
                error.FileNotFound => {
                    if (seen) return error.CorruptLog;
                    continue;
                },
                else => |e| return e,
            };
            seen = true;
            defer allocator.free(bytes);
            var lines = std.mem.splitScalar(u8, bytes, '\n');
            while (lines.next()) |line| {
                if (line.len == 0) continue;
                const parsed = parseLine(line) orelse return error.CorruptLog;
                if (parsed.seq <= after_seq) continue;
                try visitor.visit(parsed.kind, parsed.payload);
            }
        }
    }

    pub fn compactSealed(self: *Log, keep_after_seq: u64) !void {
        if (self.segment <= 1) return;
        var cwd = Io.Dir.cwd();
        var dir = cwd.openDir(self.io, self.dir_path, .{}) catch |err| switch (err) {
            error.FileNotFound => return,
            else => |e| return e,
        };
        defer dir.close(self.io);

        var segment: u32 = 1;
        while (segment < self.segment) : (segment += 1) {
            const name = try std.fmt.allocPrint(self.allocator, "seg-{d:0>4}.log", .{segment});
            defer self.allocator.free(name);
            const bytes = dir.readFileAlloc(self.io, name, self.allocator, .limited(4 * 1024 * 1024)) catch |err| switch (err) {
                error.FileNotFound => continue,
                else => |e| return e,
            };
            defer self.allocator.free(bytes);
            const max_seq = try maxSeqInSegment(bytes);
            if (max_seq > keep_after_seq) break;
            try deleteSegment(self.io, dir, name);
        }
    }

    fn recover(self: *Log) !void {
        var cwd = Io.Dir.cwd();
        var dir = cwd.openDir(self.io, self.dir_path, .{ .iterate = true }) catch |err| switch (err) {
            error.FileNotFound => return,
            else => |e| return e,
        };
        defer dir.close(self.io);

        var segments: std.ArrayList(u32) = .empty;
        defer segments.deinit(self.allocator);
        var iterator = dir.iterate();
        while (try iterator.next(self.io)) |entry| {
            if (entry.kind != .file) continue;
            const number = parseSegmentName(entry.name) orelse continue;
            try segments.append(self.allocator, number);
        }
        if (segments.items.len == 0) return;
        std.mem.sort(u32, segments.items, {}, std.sort.asc(u32));
        var index: usize = 1;
        while (index < segments.items.len) : (index += 1) {
            if (segments.items[index] != segments.items[index - 1] + 1) return error.CorruptLog;
        }

        var max_seq: u64 = 0;
        var last_segment: u32 = segments.items[0];
        var last_count: u32 = 0;
        for (segments.items) |segment| {
            const name = try std.fmt.allocPrint(self.allocator, "seg-{d:0>4}.log", .{segment});
            defer self.allocator.free(name);
            const bytes = try dir.readFileAlloc(self.io, name, self.allocator, .limited(4 * 1024 * 1024));
            defer self.allocator.free(bytes);
            const recovered = try recoverSegment(self.io, dir, name, bytes);
            var lines = std.mem.splitScalar(u8, recovered.bytes, '\n');
            var count: u32 = 0;
            while (lines.next()) |line| {
                if (line.len == 0) continue;
                const parsed = parseLine(line) orelse return error.CorruptLog;
                if (parsed.seq > max_seq) max_seq = parsed.seq;
                count += 1;
            }
            last_segment = segment;
            last_count = count;
            if (recovered.owned) self.allocator.free(recovered.bytes);
        }
        if (max_seq > 0) {
            self.next_seq = max_seq + 1;
            self.segment = last_segment;
            self.records_in_segment = last_count;
        }
    }
};

const Parsed = struct {
    seq: u64,
    kind: []const u8,
    payload: []const u8,
};

fn parseSegmentName(name: []const u8) ?u32 {
    const prefix = "seg-";
    const suffix = ".log";
    if (name.len <= prefix.len + suffix.len) return null;
    if (!std.mem.startsWith(u8, name, prefix)) return null;
    if (!std.mem.endsWith(u8, name, suffix)) return null;
    const digits = name[prefix.len .. name.len - suffix.len];
    if (digits.len == 0) return null;
    for (digits) |digit| {
        if (digit < '0' or digit > '9') return null;
    }
    const number = std.fmt.parseInt(u32, digits, 10) catch return null;
    if (number == 0) return null;
    return number;
}

fn deleteSegment(io: Io, dir: Io.Dir, name: []const u8) !void {
    try dir.deleteFile(io, name);
    const dir_file = try dir.openFile(io, ".", .{ .allow_directory = true });
    defer dir_file.close(io);
    try dir_file.sync(io);
}

fn maxSeqInSegment(bytes: []const u8) Error!u64 {
    var max_seq: u64 = 0;
    var lines = std.mem.splitScalar(u8, bytes, '\n');
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        const parsed = parseLine(line) orelse return error.CorruptLog;
        if (parsed.seq > max_seq) max_seq = parsed.seq;
    }
    return max_seq;
}

fn parseLine(line: []const u8) ?Parsed {
    const first = std.mem.indexOfScalar(u8, line, '|') orelse return null;
    const second = std.mem.indexOfScalarPos(u8, line, first + 1, '|') orelse return null;
    const last = std.mem.lastIndexOfScalar(u8, line, '|') orelse return null;
    if (last <= second) return null;
    const seq = std.fmt.parseInt(u64, line[0..first], 10) catch return null;
    const kind = line[first + 1 .. second];
    const payload = line[second + 1 .. last];
    const crc = std.fmt.parseInt(u32, line[last + 1 ..], 16) catch return null;
    if (crc32(kind, payload) != crc) return null;
    return .{ .seq = seq, .kind = kind, .payload = payload };
}

const Recovered = struct {
    bytes: []const u8,
    owned: bool,
};

fn recoverSegment(io: Io, dir: Io.Dir, name: []const u8, bytes: []const u8) !Recovered {
    if (bytes.len == 0 or bytes[bytes.len - 1] == '\n') return .{ .bytes = bytes, .owned = false };
    const cut = std.mem.lastIndexOfScalar(u8, bytes, '\n');
    const keep: usize = if (cut) |idx| idx + 1 else 0;
    const file = try dir.openFile(io, name, .{ .mode = .read_write });
    defer file.close(io);
    try file.setLength(io, keep);
    try file.sync(io);
    return .{ .bytes = bytes[0..keep], .owned = false };
}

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

test "reopen restores the next sequence" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_path = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer std.testing.allocator.free(dir_path);
    {
        var log = try Log.open(std.testing.allocator, io, dir_path, 8);
        defer log.deinit();
        _ = try log.append("event", "a");
        _ = try log.append("event", "b");
    }
    var log = try Log.open(std.testing.allocator, io, dir_path, 8);
    defer log.deinit();
    try std.testing.expectEqual(@as(u64, 3), try log.append("event", "c"));
}

test "truncated log tail is recovered" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_path = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer std.testing.allocator.free(dir_path);
    {
        var log = try Log.open(std.testing.allocator, io, dir_path, 8);
        defer log.deinit();
        _ = try log.append("commit", "m1");
    }
    const path = try std.fmt.allocPrint(std.testing.allocator, "{s}/seg-0001.log", .{dir_path});
    defer std.testing.allocator.free(path);
    const file = try Io.Dir.cwd().openFile(io, path, .{ .mode = .read_write });
    defer file.close(io);
    const end = try file.length(io);
    try file.writePositionalAll(io, "9|commit|torn", end);
    var log = try Log.open(std.testing.allocator, io, dir_path, 8);
    defer log.deinit();
    try std.testing.expectEqual(@as(u64, 2), log.next_seq);
    const Count = struct {
        n: u32 = 0,
        pub fn visit(self: *@This(), kind: []const u8, payload: []const u8) !void {
            _ = kind;
            _ = payload;
            self.n += 1;
        }
    };
    var count = Count{};
    try log.replayAfter(std.testing.allocator, 0, &count);
    try std.testing.expectEqual(@as(u32, 1), count.n);
}

fn segmentPath(allocator: Allocator, dir_path: []const u8, segment: u32) ![]u8 {
    return std.fmt.allocPrint(allocator, "{s}/seg-{d:0>4}.log", .{ dir_path, segment });
}

fn fileExists(io: Io, path: []const u8) !bool {
    const file = Io.Dir.cwd().openFile(io, path, .{}) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => |e| return e,
    };
    file.close(io);
    return true;
}

test "compact removes sealed segments covered by the snapshot sequence" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_path = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer std.testing.allocator.free(dir_path);
    var log = try Log.open(std.testing.allocator, io, dir_path, 2);
    defer log.deinit();
    _ = try log.append("event", "a");
    _ = try log.append("event", "b");
    _ = try log.append("event", "c");
    _ = try log.append("event", "d");
    _ = try log.append("event", "e");
    try std.testing.expectEqual(@as(u32, 3), log.segment);
    try log.compactSealed(4);
    const first = try segmentPath(std.testing.allocator, dir_path, 1);
    defer std.testing.allocator.free(first);
    const second = try segmentPath(std.testing.allocator, dir_path, 2);
    defer std.testing.allocator.free(second);
    const third = try segmentPath(std.testing.allocator, dir_path, 3);
    defer std.testing.allocator.free(third);
    try std.testing.expect(!try fileExists(io, first));
    try std.testing.expect(!try fileExists(io, second));
    try std.testing.expect(try fileExists(io, third));
}

test "reopen after compact restores sequence and remaining records" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_path = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer std.testing.allocator.free(dir_path);
    {
        var log = try Log.open(std.testing.allocator, io, dir_path, 2);
        defer log.deinit();
        _ = try log.append("event", "a");
        _ = try log.append("event", "b");
        _ = try log.append("event", "c");
        _ = try log.append("event", "d");
        _ = try log.append("event", "e");
        try log.compactSealed(4);
    }
    var log = try Log.open(std.testing.allocator, io, dir_path, 2);
    defer log.deinit();
    try std.testing.expectEqual(@as(u64, 6), log.next_seq);
    try std.testing.expectEqual(@as(u32, 3), log.segment);
    const Count = struct {
        n: u32 = 0,
        pub fn visit(self: *@This(), kind: []const u8, payload: []const u8) !void {
            _ = kind;
            _ = payload;
            self.n += 1;
        }
    };
    var after = Count{};
    try log.replayAfter(std.testing.allocator, 4, &after);
    try std.testing.expectEqual(@as(u32, 1), after.n);
    try std.testing.expectEqual(@as(u64, 6), try log.append("event", "f"));
}

test "compact keeps a sealed segment still needed after the retained sequence" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_path = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer std.testing.allocator.free(dir_path);
    var log = try Log.open(std.testing.allocator, io, dir_path, 2);
    defer log.deinit();
    _ = try log.append("event", "a");
    _ = try log.append("event", "b");
    _ = try log.append("event", "c");
    _ = try log.append("event", "d");
    _ = try log.append("event", "e");
    try log.compactSealed(2);
    const first = try segmentPath(std.testing.allocator, dir_path, 1);
    defer std.testing.allocator.free(first);
    const second = try segmentPath(std.testing.allocator, dir_path, 2);
    defer std.testing.allocator.free(second);
    try std.testing.expect(!try fileExists(io, first));
    try std.testing.expect(try fileExists(io, second));
    const Count = struct {
        n: u32 = 0,
        pub fn visit(self: *@This(), kind: []const u8, payload: []const u8) !void {
            _ = kind;
            _ = payload;
            self.n += 1;
        }
    };
    var after = Count{};
    try log.replayAfter(std.testing.allocator, 2, &after);
    try std.testing.expectEqual(@as(u32, 3), after.n);
}

test "compact deletes only a contiguous prefix before a kept segment" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_path = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer std.testing.allocator.free(dir_path);
    {
        var log = try Log.open(std.testing.allocator, io, dir_path, 1);
        defer log.deinit();
        _ = try log.append("event", "a");
        _ = try log.append("event", "b");
        _ = try log.append("event", "c");
        _ = try log.append("event", "d");
        try std.testing.expectEqual(@as(u32, 4), log.segment);
        const empty = try segmentPath(std.testing.allocator, dir_path, 3);
        defer std.testing.allocator.free(empty);
        try Io.Dir.cwd().writeFile(io, .{ .sub_path = empty, .data = "" });
        try log.compactSealed(1);
        const first = try segmentPath(std.testing.allocator, dir_path, 1);
        defer std.testing.allocator.free(first);
        const second = try segmentPath(std.testing.allocator, dir_path, 2);
        defer std.testing.allocator.free(second);
        const fourth = try segmentPath(std.testing.allocator, dir_path, 4);
        defer std.testing.allocator.free(fourth);
        try std.testing.expect(!try fileExists(io, first));
        try std.testing.expect(try fileExists(io, second));
        try std.testing.expect(try fileExists(io, empty));
        try std.testing.expect(try fileExists(io, fourth));
    }
    var log = try Log.open(std.testing.allocator, io, dir_path, 1);
    defer log.deinit();
    try std.testing.expectEqual(@as(u32, 4), log.segment);
    try std.testing.expectEqual(@as(u64, 5), log.next_seq);
}

test "missing sealed segment after a remaining segment fails closed" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_path = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer std.testing.allocator.free(dir_path);
    {
        var log = try Log.open(std.testing.allocator, io, dir_path, 2);
        defer log.deinit();
        _ = try log.append("event", "a");
        _ = try log.append("event", "b");
        _ = try log.append("event", "c");
        _ = try log.append("event", "d");
        _ = try log.append("event", "e");
    }
    const second = try segmentPath(std.testing.allocator, dir_path, 2);
    defer std.testing.allocator.free(second);
    try Io.Dir.cwd().deleteFile(io, second);
    try std.testing.expectError(error.CorruptLog, Log.open(std.testing.allocator, io, dir_path, 2));
}
