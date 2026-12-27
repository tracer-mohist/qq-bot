//! Durable inbound dedupe owned by the application.
//!
//! `packages/qq-api` exposes `event_id`, `msg_id`, and `msg_idx`. This store
//! records those keys. Gateway `s` is a session cursor, not a durable key.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Outcome = struct {
    reply: []u8,
    acked: bool = false,
    msg_seq: i32 = 1,
};

pub const Store = struct {
    allocator: Allocator,
    seen: std.StringHashMap(*Outcome),
    outcomes: std.ArrayList(*Outcome) = .empty,

    pub fn init(allocator: Allocator) Store {
        return .{
            .allocator = allocator,
            .seen = std.StringHashMap(*Outcome).init(allocator),
        };
    }

    pub fn deinit(self: *Store) void {
        var it = self.seen.iterator();
        while (it.next()) |entry| self.allocator.free(entry.key_ptr.*);
        self.seen.deinit();
        for (self.outcomes.items) |outcome| {
            self.allocator.free(outcome.reply);
            self.allocator.destroy(outcome);
        }
        self.outcomes.deinit(self.allocator);
        self.* = undefined;
    }

    pub fn lookup(self: *Store, keys: []const []const u8) ?*Outcome {
        for (keys) |key| {
            if (key.len == 0) continue;
            if (self.seen.get(key)) |outcome| return outcome;
        }
        return null;
    }

    pub fn record(self: *Store, keys: []const []const u8, reply: []const u8) Allocator.Error!void {
        if (self.lookup(keys)) |_| return;
        const outcome = try self.allocator.create(Outcome);
        errdefer self.allocator.destroy(outcome);
        outcome.* = .{ .reply = try self.allocator.dupe(u8, reply) };
        errdefer self.allocator.free(outcome.reply);
        try self.outcomes.append(self.allocator, outcome);
        for (keys) |key| {
            if (key.len == 0) continue;
            if (self.seen.contains(key)) continue;
            try self.seen.put(try self.allocator.dupe(u8, key), outcome);
        }
    }

    pub fn markAcked(self: *Store, keys: []const []const u8) void {
        if (self.lookup(keys)) |outcome| outcome.acked = true;
    }

    pub fn setSeq(self: *Store, keys: []const []const u8, msg_seq: i32) void {
        if (self.lookup(keys)) |outcome| outcome.msg_seq = msg_seq;
    }

    pub fn encode(self: *Store, allocator: Allocator) Allocator.Error![]u8 {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(allocator);
        var it = self.seen.iterator();
        while (it.next()) |entry| {
            try out.appendSlice(allocator, entry.key_ptr.*);
            try out.append(allocator, if (entry.value_ptr.*.acked) '1' else '0');
            try out.append(allocator, '\n');
        }
        return out.toOwnedSlice(allocator);
    }

    pub fn load(self: *Store, bytes: []const u8) Allocator.Error!void {
        var lines = std.mem.splitScalar(u8, bytes, '\n');
        while (lines.next()) |line| {
            if (line.len < 2) continue;
            const acked = line[line.len - 1] == '1';
            const key = line[0 .. line.len - 1];
            try self.record(&.{key}, "");
            if (acked) self.markAcked(&.{key});
        }
    }
};

test "any inbound key marks a duplicate" {
    var store = Store.init(std.testing.allocator);
    defer store.deinit();
    try store.record(&.{ "evt-1", "msg-1", "idx-1" }, "pong");
    try std.testing.expect(store.lookup(&.{"msg-1"}) != null);
    try std.testing.expect(store.lookup(&.{"missing"}) == null);
    store.markAcked(&.{"evt-1"});
    try std.testing.expect(store.lookup(&.{"idx-1"}).?.acked);
}
