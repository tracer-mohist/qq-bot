//! Atomic persistence of session, table, PRNG, dedupe, and outbox state.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

pub const Snapshot = struct {
    prng_seed: u64 = 1,
    prng_draws: u64 = 0,
    dedup: []const u8 = "",
    sessions: []const u8 = "",
    games: []const u8 = "",
    outbox: []const u8 = "",
    gateway_session: []const u8 = "",
    gateway_seq: i64 = 0,
    channels: []const u8 = "",
    history: []const u8 = "",
    timers: []const u8 = "",
    intents: []const u8 = "",
    deliberation: []const u8 = "",
    tools: []const u8 = "",
};

pub fn saveAtomic(io: Io, dir_path: []const u8, bytes: []const u8) !void {
    var cwd = Io.Dir.cwd();
    try cwd.createDirPath(io, dir_path);
    var dir = try cwd.openDir(io, dir_path, .{});
    defer dir.close(io);

    var atomic = try dir.createFileAtomic(io, "snapshot.json", .{ .replace = true });
    defer atomic.deinit(io);
    try atomic.file.writeStreamingAll(io, bytes);
    try atomic.file.sync(io);
    try atomic.replace(io);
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

pub fn load(io: Io, allocator: Allocator, dir_path: []const u8) !?[]u8 {
    const path = try std.fmt.allocPrint(allocator, "{s}/snapshot.json", .{dir_path});
    defer allocator.free(path);
    return Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(4 * 1024 * 1024)) catch |err| switch (err) {
        error.FileNotFound => null,
        else => |e| return e,
    };
}

pub fn encodeSnapshot(allocator: Allocator, snapshot: Snapshot) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.print(allocator, "seed {d}\ndraws {d}\nseq {d}\n", .{ snapshot.prng_seed, snapshot.prng_draws, snapshot.gateway_seq });
    try appendSection(allocator, &out, "gateway", snapshot.gateway_session);
    try appendSection(allocator, &out, "dedup", snapshot.dedup);
    try appendSection(allocator, &out, "sessions", snapshot.sessions);
    try appendSection(allocator, &out, "games", snapshot.games);
    try appendSection(allocator, &out, "outbox", snapshot.outbox);
    try appendSection(allocator, &out, "channels", snapshot.channels);
    try appendSection(allocator, &out, "history", snapshot.history);
    try appendSection(allocator, &out, "timers", snapshot.timers);
    try appendSection(allocator, &out, "intents", snapshot.intents);
    try appendSection(allocator, &out, "deliberation", snapshot.deliberation);
    try appendSection(allocator, &out, "tools", snapshot.tools);
    return out.toOwnedSlice(allocator);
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

test "atomic save then load round-trips" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_path = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer std.testing.allocator.free(dir_path);
    try saveAtomic(io, dir_path, "seed 1\n");
    try appendJournal(io, dir_path, "commit m1");
    const loaded = (try load(io, std.testing.allocator, dir_path)).?;
    defer std.testing.allocator.free(loaded);
    try std.testing.expectEqualStrings("seed 1\n", loaded);
}
