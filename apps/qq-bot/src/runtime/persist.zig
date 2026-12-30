//! Atomic persistence of session, table, dedupe, and outbox state.
//!
//! Snapshots are the load image. The previous snapshot is kept until the new
//! one verifies. Corrupt current snapshots fall back to the previous image.
//! `journal.log` records commit payloads beside the segmented event log.
//! Restore replays the segmented event log, not `journal.log`, so a durable
//! snapshot truncates `journal.log`.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

pub const Error = error{CorruptSnapshot} || Allocator.Error;

pub const Snapshot = struct {
    dedup: []const u8 = "",
    sessions: []const u8 = "",
    games: []const u8 = "",
    outbox: []const u8 = "",
    gateway_session: []const u8 = "",
    gateway_seq: i64 = 0,
    log_seq: u64 = 0,
    channels: []const u8 = "",
    history: []const u8 = "",
    intents: []const u8 = "",
    deliberation: []const u8 = "",
    tools: []const u8 = "",
};

pub const Loaded = struct {
    bytes: []u8,
    snapshot: Snapshot,
    from_previous: bool = false,
};

pub fn saveAtomic(io: Io, dir_path: []const u8, bytes: []const u8) !void {
    var cwd = Io.Dir.cwd();
    try cwd.createDirPath(io, dir_path);
    var dir = try cwd.openDir(io, dir_path, .{});
    defer dir.close(io);

    dir.copyFile("snapshot.json", dir, "snapshot.prev", io, .{ .replace = true }) catch |err| switch (err) {
        error.FileNotFound => {},
        else => |e| return e,
    };

    var atomic = try dir.createFileAtomic(io, "snapshot.json", .{ .replace = true });
    defer atomic.deinit(io);
    try atomic.file.writeStreamingAll(io, bytes);
    try atomic.file.sync(io);
    try atomic.replace(io);

    const written = try dir.readFileAlloc(io, "snapshot.json", std.heap.page_allocator, .limited(4 * 1024 * 1024));
    defer std.heap.page_allocator.free(written);
    _ = decodeSnapshot(written) catch {
        dir.copyFile("snapshot.prev", dir, "snapshot.json", io, .{ .replace = true }) catch |err| switch (err) {
            error.FileNotFound => {},
            else => |e| return e,
        };
        return error.CorruptSnapshot;
    };
}

pub fn appendJournal(io: Io, dir_path: []const u8, line: []const u8) !void {
    var cwd = Io.Dir.cwd();
    try cwd.createDirPath(io, dir_path);
    var dir = try cwd.openDir(io, dir_path, .{});
    defer dir.close(io);
    const file = dir.openFile(io, "journal.log", .{ .mode = .read_write }) catch |err| switch (err) {
        error.FileNotFound => try dir.createFile(io, "journal.log", .{ .read = true, .truncate = false }),
        else => |e| return e,
    };
    defer file.close(io);
    const end = try file.length(io);
    try file.writePositionalAll(io, line, end);
    try file.writePositionalAll(io, "\n", end + line.len);
    try file.sync(io);
}

pub fn boundJournal(io: Io, dir_path: []const u8) !void {
    var cwd = Io.Dir.cwd();
    var dir = cwd.openDir(io, dir_path, .{}) catch |err| switch (err) {
        error.FileNotFound => return,
        else => |e| return e,
    };
    defer dir.close(io);
    const file = dir.openFile(io, "journal.log", .{ .mode = .read_write }) catch |err| switch (err) {
        error.FileNotFound => return,
        else => |e| return e,
    };
    defer file.close(io);
    try file.setLength(io, 0);
    try file.sync(io);
}

pub fn retainedLogSeq(io: Io, allocator: Allocator, dir_path: []const u8) !?u64 {
    if (try readNamed(io, allocator, dir_path, "snapshot.json")) |bytes| {
        defer allocator.free(bytes);
        if (decodeSnapshot(bytes)) |snapshot| {
            var oldest = snapshot.log_seq;
            if (try readNamed(io, allocator, dir_path, "snapshot.prev")) |prev_bytes| {
                defer allocator.free(prev_bytes);
                // A valid current snapshot is the load image. A corrupt previous
                // image cannot be used for fallback, matching loadValid.
                if (decodeSnapshot(prev_bytes)) |previous| {
                    oldest = @min(oldest, previous.log_seq);
                } else |err| switch (err) {
                    error.CorruptSnapshot => {},
                    error.OutOfMemory => return err,
                }
            }
            return oldest;
        } else |err| switch (err) {
            error.CorruptSnapshot => {},
            error.OutOfMemory => return err,
        }
    }
    if (try readNamed(io, allocator, dir_path, "snapshot.prev")) |bytes| {
        defer allocator.free(bytes);
        const snapshot = try decodeSnapshot(bytes);
        return snapshot.log_seq;
    }
    if (try fileExists(io, dir_path, "snapshot.json")) return error.CorruptSnapshot;
    return null;
}

pub fn recoverJournal(io: Io, allocator: Allocator, dir_path: []const u8) !void {
    var cwd = Io.Dir.cwd();
    var dir = cwd.openDir(io, dir_path, .{}) catch |err| switch (err) {
        error.FileNotFound => return,
        else => |e| return e,
    };
    defer dir.close(io);
    const bytes = dir.readFileAlloc(io, "journal.log", allocator, .limited(4 * 1024 * 1024)) catch |err| switch (err) {
        error.FileNotFound => return,
        else => |e| return e,
    };
    defer allocator.free(bytes);
    if (bytes.len == 0 or bytes[bytes.len - 1] == '\n') return;
    const cut = std.mem.lastIndexOfScalar(u8, bytes, '\n') orelse 0;
    const keep: u64 = if (cut == 0 and bytes[0] != '\n') 0 else cut + 1;
    const file = try dir.openFile(io, "journal.log", .{ .mode = .read_write });
    defer file.close(io);
    try file.setLength(io, keep);
    try file.sync(io);
}

pub fn load(io: Io, allocator: Allocator, dir_path: []const u8) !?[]u8 {
    const loaded = try loadValid(io, allocator, dir_path) orelse return null;
    return loaded.bytes;
}

pub fn loadValid(io: Io, allocator: Allocator, dir_path: []const u8) !?Loaded {
    if (try readNamed(io, allocator, dir_path, "snapshot.json")) |bytes| {
        if (decodeSnapshot(bytes)) |snapshot| {
            return .{ .bytes = bytes, .snapshot = snapshot };
        } else |_| {
            allocator.free(bytes);
        }
    }
    if (try readNamed(io, allocator, dir_path, "snapshot.prev")) |bytes| {
        if (decodeSnapshot(bytes)) |snapshot| {
            return .{ .bytes = bytes, .snapshot = snapshot, .from_previous = true };
        } else |_| {
            allocator.free(bytes);
            return error.CorruptSnapshot;
        }
    }
    if (try fileExists(io, dir_path, "snapshot.json")) return error.CorruptSnapshot;
    return null;
}

pub fn encodeSnapshot(allocator: Allocator, snapshot: Snapshot) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.print(allocator, "seq {d}\nlogseq {d}\n", .{
        snapshot.gateway_seq,
        snapshot.log_seq,
    });
    try appendSection(allocator, &out, "gateway", snapshot.gateway_session);
    try appendSection(allocator, &out, "dedup", snapshot.dedup);
    try appendSection(allocator, &out, "sessions", snapshot.sessions);
    try appendSection(allocator, &out, "games", snapshot.games);
    try appendSection(allocator, &out, "outbox", snapshot.outbox);
    try appendSection(allocator, &out, "channels", snapshot.channels);
    try appendSection(allocator, &out, "history", snapshot.history);
    try appendSection(allocator, &out, "intents", snapshot.intents);
    try appendSection(allocator, &out, "deliberation", snapshot.deliberation);
    try appendSection(allocator, &out, "tools", snapshot.tools);
    return out.toOwnedSlice(allocator);
}

pub fn decodeSnapshot(bytes: []const u8) Error!Snapshot {
    var snapshot = Snapshot{};
    var offset: usize = 0;
    snapshot.gateway_seq = @intCast(try parseHeader(bytes, &offset, "seq "));
    snapshot.log_seq = try parseHeader(bytes, &offset, "logseq ");
    snapshot.gateway_session = try parseSection(bytes, &offset, "gateway");
    snapshot.dedup = try parseSection(bytes, &offset, "dedup");
    snapshot.sessions = try parseSection(bytes, &offset, "sessions");
    snapshot.games = try parseSection(bytes, &offset, "games");
    snapshot.outbox = try parseSection(bytes, &offset, "outbox");
    snapshot.channels = try parseSection(bytes, &offset, "channels");
    snapshot.history = try parseSection(bytes, &offset, "history");
    snapshot.intents = try parseSection(bytes, &offset, "intents");
    if (offset < bytes.len and std.mem.startsWith(u8, bytes[offset..], "[deliberation ")) {
        snapshot.deliberation = try parseSection(bytes, &offset, "deliberation");
    }
    if (offset < bytes.len and std.mem.startsWith(u8, bytes[offset..], "[tools ")) {
        snapshot.tools = try parseSection(bytes, &offset, "tools");
    }
    while (offset < bytes.len and (bytes[offset] == '\n' or bytes[offset] == '\r')) offset += 1;
    if (offset < bytes.len) return error.CorruptSnapshot;
    return snapshot;
}

pub fn saveChannel(io: Io, dir_path: []const u8, channel_key: []const u8, game_id: []const u8) !void {
    var cwd = Io.Dir.cwd();
    const channels = try std.fmt.allocPrint(std.heap.page_allocator, "{s}/channels", .{dir_path});
    defer std.heap.page_allocator.free(channels);
    try cwd.createDirPath(io, channels);
    var dir = try cwd.openDir(io, channels, .{});
    defer dir.close(io);
    const name = try channelFileName(std.heap.page_allocator, channel_key);
    defer std.heap.page_allocator.free(name);
    var atomic = try dir.createFileAtomic(io, name, .{ .replace = true });
    defer atomic.deinit(io);
    try atomic.file.writeStreamingAll(io, game_id);
    try atomic.file.sync(io);
    try atomic.replace(io);
}

fn channelFileName(allocator: Allocator, channel_key: []const u8) Allocator.Error![]u8 {
    const name = try allocator.dupe(u8, channel_key);
    for (name) |*c| {
        if (c.* == ':' or c.* == '/') c.* = '_';
    }
    return name;
}

fn appendSection(allocator: Allocator, out: *std.ArrayList(u8), name: []const u8, body: []const u8) Allocator.Error!void {
    try out.print(allocator, "[{s} {d}]\n", .{ name, body.len });
    try out.appendSlice(allocator, body);
    if (body.len == 0 or body[body.len - 1] != '\n') try out.append(allocator, '\n');
}

fn parseHeader(bytes: []const u8, offset: *usize, prefix: []const u8) Error!u64 {
    if (offset.* >= bytes.len) return error.CorruptSnapshot;
    const line_end = std.mem.indexOfScalarPos(u8, bytes, offset.*, '\n') orelse return error.CorruptSnapshot;
    const line = bytes[offset.*..line_end];
    if (!std.mem.startsWith(u8, line, prefix)) return error.CorruptSnapshot;
    const value = std.fmt.parseInt(u64, line[prefix.len..], 10) catch return error.CorruptSnapshot;
    offset.* = line_end + 1;
    return value;
}

fn parseSection(bytes: []const u8, offset: *usize, name: []const u8) Error![]const u8 {
    if (offset.* >= bytes.len) return error.CorruptSnapshot;
    const line_end = std.mem.indexOfScalarPos(u8, bytes, offset.*, '\n') orelse return error.CorruptSnapshot;
    const line = bytes[offset.*..line_end];
    if (line.len < 4 or line[0] != '[' or line[line.len - 1] != ']') return error.CorruptSnapshot;
    const inner = line[1 .. line.len - 1];
    const space = std.mem.lastIndexOfScalar(u8, inner, ' ') orelse return error.CorruptSnapshot;
    if (!std.mem.eql(u8, inner[0..space], name)) return error.CorruptSnapshot;
    const len = std.fmt.parseInt(usize, inner[space + 1 ..], 10) catch return error.CorruptSnapshot;
    offset.* = line_end + 1;
    if (offset.* + len > bytes.len) return error.CorruptSnapshot;
    const body = bytes[offset.* .. offset.* + len];
    offset.* += len;
    if (offset.* < bytes.len and bytes[offset.*] == '\n' and (len == 0 or body[len - 1] != '\n')) {
        offset.* += 1;
    }
    return body;
}

fn readNamed(io: Io, allocator: Allocator, dir_path: []const u8, name: []const u8) !?[]u8 {
    const path = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ dir_path, name });
    defer allocator.free(path);
    return Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(4 * 1024 * 1024)) catch |err| switch (err) {
        error.FileNotFound => null,
        else => |e| return e,
    };
}

fn fileExists(io: Io, dir_path: []const u8, name: []const u8) !bool {
    const path = try std.fmt.allocPrint(std.heap.page_allocator, "{s}/{s}", .{ dir_path, name });
    defer std.heap.page_allocator.free(path);
    const file = Io.Dir.cwd().openFile(io, path, .{}) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => |e| return e,
    };
    file.close(io);
    return true;
}

test "atomic save then load round-trips" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_path = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer std.testing.allocator.free(dir_path);
    const encoded = try encodeSnapshot(std.testing.allocator, .{ .sessions = "S c2c:u\n" });
    defer std.testing.allocator.free(encoded);
    try saveAtomic(io, dir_path, encoded);
    try appendJournal(io, dir_path, "commit m1");
    const loaded = (try loadValid(io, std.testing.allocator, dir_path)).?;
    defer std.testing.allocator.free(loaded.bytes);
    try std.testing.expectEqualStrings("S c2c:u\n", loaded.snapshot.sessions);
}

test "corrupt current snapshot falls back to previous" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_path = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer std.testing.allocator.free(dir_path);
    const first = try encodeSnapshot(std.testing.allocator, .{ .sessions = "S one\n" });
    defer std.testing.allocator.free(first);
    try saveAtomic(io, dir_path, first);
    const second = try encodeSnapshot(std.testing.allocator, .{ .sessions = "S two\n" });
    defer std.testing.allocator.free(second);
    try saveAtomic(io, dir_path, second);
    const path = try std.fmt.allocPrint(std.testing.allocator, "{s}/snapshot.json", .{dir_path});
    defer std.testing.allocator.free(path);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = "not a snapshot" });
    const loaded = (try loadValid(io, std.testing.allocator, dir_path)).?;
    defer std.testing.allocator.free(loaded.bytes);
    try std.testing.expect(loaded.from_previous);
    try std.testing.expectEqualStrings("S one\n", loaded.snapshot.sessions);
}

test "corrupt current and previous snapshots fail closed" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_path = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer std.testing.allocator.free(dir_path);
    const first = try encodeSnapshot(std.testing.allocator, .{ .sessions = "S one\n" });
    defer std.testing.allocator.free(first);
    try saveAtomic(io, dir_path, first);
    try saveAtomic(io, dir_path, first);
    const current = try std.fmt.allocPrint(std.testing.allocator, "{s}/snapshot.json", .{dir_path});
    defer std.testing.allocator.free(current);
    const previous = try std.fmt.allocPrint(std.testing.allocator, "{s}/snapshot.prev", .{dir_path});
    defer std.testing.allocator.free(previous);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = current, .data = "bad" });
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = previous, .data = "also-bad" });
    try std.testing.expectError(error.CorruptSnapshot, loadValid(io, std.testing.allocator, dir_path));
}

test "truncated journal tail is dropped" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_path = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer std.testing.allocator.free(dir_path);
    try appendJournal(io, dir_path, "commit m1");
    const path = try std.fmt.allocPrint(std.testing.allocator, "{s}/journal.log", .{dir_path});
    defer std.testing.allocator.free(path);
    const file = try Io.Dir.cwd().openFile(io, path, .{ .mode = .read_write });
    defer file.close(io);
    const end = try file.length(io);
    try file.writePositionalAll(io, "partial", end);
    try recoverJournal(io, std.testing.allocator, dir_path);
    const bytes = try Io.Dir.cwd().readFileAlloc(io, path, std.testing.allocator, .limited(1024));
    defer std.testing.allocator.free(bytes);
    try std.testing.expectEqualStrings("commit m1\n", bytes);
}

test "snapshot seed header is rejected" {
    const encoded = try encodeSnapshot(std.testing.allocator, .{ .sessions = "S c2c:u\n" });
    defer std.testing.allocator.free(encoded);
    const with_seed = try std.fmt.allocPrint(std.testing.allocator, "seed 1\n{s}", .{encoded});
    defer std.testing.allocator.free(with_seed);
    try std.testing.expectError(error.CorruptSnapshot, decodeSnapshot(with_seed));
}

test "snapshot timers section is rejected" {
    const encoded = try encodeSnapshot(std.testing.allocator, .{ .sessions = "S c2c:u\n" });
    defer std.testing.allocator.free(encoded);
    const marker = "[intents ";
    const at = std.mem.indexOf(u8, encoded, marker) orelse return error.TestUnexpectedResult;
    const with_timers = try std.fmt.allocPrint(std.testing.allocator, "{s}[timers 0]\n\n{s}", .{ encoded[0..at], encoded[at..] });
    defer std.testing.allocator.free(with_timers);
    try std.testing.expectError(error.CorruptSnapshot, decodeSnapshot(with_timers));
}

test "retained log sequence is the oldest valid snapshot" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_path = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer std.testing.allocator.free(dir_path);
    const first = try encodeSnapshot(std.testing.allocator, .{ .sessions = "S one\n", .log_seq = 3 });
    defer std.testing.allocator.free(first);
    try saveAtomic(io, dir_path, first);
    try std.testing.expectEqual(@as(?u64, 3), try retainedLogSeq(io, std.testing.allocator, dir_path));
    const second = try encodeSnapshot(std.testing.allocator, .{ .sessions = "S two\n", .log_seq = 8 });
    defer std.testing.allocator.free(second);
    try saveAtomic(io, dir_path, second);
    try std.testing.expectEqual(@as(?u64, 3), try retainedLogSeq(io, std.testing.allocator, dir_path));
}

test "corrupt retained snapshot is not ignored" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_path = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer std.testing.allocator.free(dir_path);
    const first = try encodeSnapshot(std.testing.allocator, .{ .sessions = "S one\n", .log_seq = 3 });
    defer std.testing.allocator.free(first);
    try saveAtomic(io, dir_path, first);
    const second = try encodeSnapshot(std.testing.allocator, .{ .sessions = "S two\n", .log_seq = 8 });
    defer std.testing.allocator.free(second);
    try saveAtomic(io, dir_path, second);
    const current = try std.fmt.allocPrint(std.testing.allocator, "{s}/snapshot.json", .{dir_path});
    defer std.testing.allocator.free(current);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = current, .data = "corrupt-current" });
    try std.testing.expectEqual(@as(?u64, 3), try retainedLogSeq(io, std.testing.allocator, dir_path));
    const previous = try std.fmt.allocPrint(std.testing.allocator, "{s}/snapshot.prev", .{dir_path});
    defer std.testing.allocator.free(previous);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = previous, .data = "corrupt-prev" });
    try std.testing.expectError(error.CorruptSnapshot, retainedLogSeq(io, std.testing.allocator, dir_path));
}

test "durable snapshot bounds journal.log" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_path = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer std.testing.allocator.free(dir_path);
    try appendJournal(io, dir_path, "commit m1");
    try appendJournal(io, dir_path, "commit m2");
    try boundJournal(io, dir_path);
    const path = try std.fmt.allocPrint(std.testing.allocator, "{s}/journal.log", .{dir_path});
    defer std.testing.allocator.free(path);
    const bytes = try Io.Dir.cwd().readFileAlloc(io, path, std.testing.allocator, .limited(1024));
    defer std.testing.allocator.free(bytes);
    try std.testing.expectEqual(@as(usize, 0), bytes.len);
}
