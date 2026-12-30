//! Durable inbound dedupe owned by the application.
//!
//! `packages/qq-api` exposes `event_id`, `msg_id`, and `msg_idx`. This store
//! records those keys. Gateway `s` is a session cursor, not a durable key.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Outcome = struct {
    reply: []u8,
    acked: bool = false,
    dropped: bool = false,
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
        if (self.lookup(keys)) |outcome| {
            outcome.acked = true;
            outcome.dropped = false;
        }
    }

    pub fn markDropped(self: *Store, keys: []const []const u8) void {
        if (self.lookup(keys)) |outcome| {
            outcome.dropped = true;
            outcome.acked = false;
        }
    }

    pub fn setSeq(self: *Store, keys: []const []const u8, msg_seq: i32) void {
        if (self.lookup(keys)) |outcome| outcome.msg_seq = msg_seq;
    }

    pub fn encode(self: *Store, allocator: Allocator) Allocator.Error![]u8 {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(allocator);
        var emitted = std.AutoHashMap(*Outcome, void).init(allocator);
        defer emitted.deinit();
        var it = self.seen.iterator();
        while (it.next()) |entry| {
            const outcome = entry.value_ptr.*;
            if (emitted.contains(outcome)) continue;
            try emitted.put(outcome, {});
            const flag: []const u8 = if (outcome.acked) "1" else if (outcome.dropped) "2" else "0";
            try out.appendSlice(allocator, flag);
            try out.append(allocator, ' ');
            try out.print(allocator, "{d} ", .{outcome.msg_seq});
            var keys = self.seen.iterator();
            var first = true;
            while (keys.next()) |alias| {
                if (alias.value_ptr.* != outcome) continue;
                if (!first) try out.append(allocator, ',');
                try appendEscaped(allocator, &out, alias.key_ptr.*);
                first = false;
            }
            try out.append(allocator, '\t');
            try appendEscaped(allocator, &out, outcome.reply);
            try out.append(allocator, '\n');
        }
        return out.toOwnedSlice(allocator);
    }

    pub fn load(self: *Store, bytes: []const u8) Allocator.Error!void {
        var lines = std.mem.splitScalar(u8, bytes, '\n');
        while (lines.next()) |line| {
            if (line.len < 2) continue;
            if (line[0] == '0' or line[0] == '1' or line[0] == '2') {
                if (std.mem.indexOfScalar(u8, line, '\t')) |_| {
                    try self.loadOutcome(line);
                    continue;
                }
            }
            const acked = line[line.len - 1] == '1';
            const dropped = line[line.len - 1] == '2';
            const key = line[0 .. line.len - 1];
            try self.record(&.{key}, "");
            if (acked) self.markAcked(&.{key});
            if (dropped) self.markDropped(&.{key});
        }
    }

    fn loadOutcome(self: *Store, line: []const u8) Allocator.Error!void {
        const tab = std.mem.indexOfScalar(u8, line, '\t') orelse return;
        const head = line[0..tab];
        const reply = try unescape(self.allocator, line[tab + 1 ..]);
        defer self.allocator.free(reply);
        var parts = std.mem.splitScalar(u8, head, ' ');
        const flag = (parts.next() orelse return);
        if (flag.len == 0) return;
        const acked = flag[0] == '1';
        const dropped = flag[0] == '2';
        const seq = std.fmt.parseInt(i32, parts.next() orelse "1", 10) catch 1;
        const key_blob = parts.rest();
        var keys_buf: [8][]u8 = undefined;
        var key_count: usize = 0;
        var aliases = std.mem.splitScalar(u8, key_blob, ',');
        while (aliases.next()) |alias| {
            if (alias.len == 0 or key_count >= keys_buf.len) continue;
            keys_buf[key_count] = try unescape(self.allocator, alias);
            key_count += 1;
        }
        defer {
            for (keys_buf[0..key_count]) |key| self.allocator.free(key);
        }
        var keys: [8][]const u8 = undefined;
        for (keys_buf[0..key_count], 0..) |key, i| keys[i] = key;
        try self.record(keys[0..key_count], reply);
        self.setSeq(keys[0..key_count], seq);
        if (acked) self.markAcked(keys[0..key_count]);
        if (dropped) self.markDropped(keys[0..key_count]);
    }
};

fn appendEscaped(allocator: Allocator, out: *std.ArrayList(u8), text: []const u8) Allocator.Error!void {
    for (text) |c| {
        switch (c) {
            '\\' => try out.appendSlice(allocator, "\\\\"),
            '\n' => try out.appendSlice(allocator, "\\n"),
            '\t' => try out.appendSlice(allocator, "\\t"),
            ',' => try out.appendSlice(allocator, "\\,"),
            else => try out.append(allocator, c),
        }
    }
}

fn unescape(allocator: Allocator, text: []const u8) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var i: usize = 0;
    while (i < text.len) : (i += 1) {
        if (text[i] == '\\' and i + 1 < text.len) {
            i += 1;
            try out.append(allocator, switch (text[i]) {
                'n' => '\n',
                't' => '\t',
                else => text[i],
            });
        } else {
            try out.append(allocator, text[i]);
        }
    }
    return out.toOwnedSlice(allocator);
}

test "any inbound key marks a duplicate" {
    var store = Store.init(std.testing.allocator);
    defer store.deinit();
    try store.record(&.{ "evt-1", "msg-1", "idx-1" }, "pong");
    try std.testing.expect(store.lookup(&.{"msg-1"}) != null);
    try std.testing.expect(store.lookup(&.{"missing"}) == null);
    store.markAcked(&.{"evt-1"});
    try std.testing.expect(store.lookup(&.{"idx-1"}).?.acked);
}

test "dedup snapshot restores reply and msg_seq" {
    var store = Store.init(std.testing.allocator);
    defer store.deinit();
    try store.record(&.{ "evt-1", "msg-1" }, "pong");
    store.setSeq(&.{"msg-1"}, 3);
    store.markAcked(&.{"evt-1"});
    const encoded = try store.encode(std.testing.allocator);
    defer std.testing.allocator.free(encoded);
    var restored = Store.init(std.testing.allocator);
    defer restored.deinit();
    try restored.load(encoded);
    const outcome = restored.lookup(&.{"msg-1"}).?;
    try std.testing.expectEqualStrings("pong", outcome.reply);
    try std.testing.expectEqual(@as(i32, 3), outcome.msg_seq);
    try std.testing.expect(outcome.acked);
}

test "dedup snapshot restores a dropped send" {
    var store = Store.init(std.testing.allocator);
    defer store.deinit();
    try store.record(&.{ "evt-2", "msg-2" }, "pong");
    store.setSeq(&.{"msg-2"}, 1);
    store.markDropped(&.{"msg-2"});
    const encoded = try store.encode(std.testing.allocator);
    defer std.testing.allocator.free(encoded);
    var restored = Store.init(std.testing.allocator);
    defer restored.deinit();
    try restored.load(encoded);
    const outcome = restored.lookup(&.{"msg-2"}).?;
    try std.testing.expect(!outcome.acked);
    try std.testing.expect(outcome.dropped);
    try std.testing.expectEqualStrings("pong", outcome.reply);
}
