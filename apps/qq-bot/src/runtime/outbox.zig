//! Pending outbound replies with splitting and a minimum send interval.

const std = @import("std");
const Allocator = std.mem.Allocator;
const ports = @import("../ports.zig");

pub const Item = struct {
    target: ports.ReplyTarget,
    user_openid_owned: []u8,
    group_openid_owned: []u8,
    message_id_owned: []u8,
    content: []u8,
    msg_seq: i32 = 1,
};

pub const Outbox = struct {
    allocator: Allocator,
    items: std.ArrayList(Item) = .empty,
    max_chars: u32,
    min_interval_ms: u32,
    last_send_ms: i64 = 0,
    next_seq: std.StringHashMap(i32),

    pub fn init(allocator: Allocator, max_chars: u32, min_interval_ms: u32) Outbox {
        return .{
            .allocator = allocator,
            .max_chars = max_chars,
            .min_interval_ms = min_interval_ms,
            .next_seq = std.StringHashMap(i32).init(allocator),
        };
    }

    pub fn deinit(self: *Outbox) void {
        for (self.items.items) |item| freeItem(self.allocator, item);
        self.items.deinit(self.allocator);
        var it = self.next_seq.iterator();
        while (it.next()) |entry| self.allocator.free(entry.key_ptr.*);
        self.next_seq.deinit();
        self.* = undefined;
    }

    pub fn enqueue(self: *Outbox, target: ports.ReplyTarget, content: []const u8) Allocator.Error!void {
        const chunks = try split(self.allocator, content, self.max_chars);
        defer {
            for (chunks) |chunk| self.allocator.free(chunk);
            self.allocator.free(chunks);
        }
        for (chunks, 0..) |chunk, i| {
            const user = try self.allocator.dupe(u8, target.user_openid);
            errdefer self.allocator.free(user);
            const group = try self.allocator.dupe(u8, target.group_openid);
            errdefer self.allocator.free(group);
            const msg_id = try self.allocator.dupe(u8, target.message_id);
            errdefer self.allocator.free(msg_id);
            const seq = try self.takeSeq(target.message_id);
            _ = i;
            try self.items.append(self.allocator, .{
                .target = .{
                    .kind = target.kind,
                    .user_openid = user,
                    .group_openid = group,
                    .message_id = msg_id,
                },
                .user_openid_owned = user,
                .group_openid_owned = group,
                .message_id_owned = msg_id,
                .content = try self.allocator.dupe(u8, chunk),
                .msg_seq = seq,
            });
        }
    }

    pub fn ready(self: *Outbox, now_ms: i64) bool {
        if (self.items.items.len == 0) return false;
        if (self.last_send_ms == 0) return true;
        return now_ms - self.last_send_ms >= self.min_interval_ms;
    }

    pub fn pop(self: *Outbox) ?Item {
        if (self.items.items.len == 0) return null;
        return self.items.orderedRemove(0);
    }

    pub fn markSent(self: *Outbox, now_ms: i64) void {
        self.last_send_ms = now_ms;
    }

    pub fn retry(self: *Outbox, item: Item) Allocator.Error!void {
        try self.items.insert(self.allocator, 0, item);
    }

    fn takeSeq(self: *Outbox, msg_id: []const u8) Allocator.Error!i32 {
        if (self.next_seq.getPtr(msg_id)) |seq| {
            const current = seq.*;
            seq.* = current + 1;
            return current;
        }
        try self.next_seq.put(try self.allocator.dupe(u8, msg_id), 2);
        return 1;
    }
};

pub fn freeItem(allocator: Allocator, item: Item) void {
    allocator.free(item.user_openid_owned);
    allocator.free(item.group_openid_owned);
    allocator.free(item.message_id_owned);
    allocator.free(item.content);
}

pub fn split(allocator: Allocator, text: []const u8, max_chars: u32) Allocator.Error![][]u8 {
    if (text.len == 0) {
        const empty = try allocator.alloc([]u8, 1);
        empty[0] = try allocator.dupe(u8, "");
        return empty;
    }
    var chunks: std.ArrayList([]u8) = .empty;
    errdefer {
        for (chunks.items) |chunk| allocator.free(chunk);
        chunks.deinit(allocator);
    }
    var offset: usize = 0;
    const limit: usize = if (max_chars == 0) text.len else max_chars;
    while (offset < text.len) {
        const end = @min(text.len, offset + limit);
        try chunks.append(allocator, try allocator.dupe(u8, text[offset..end]));
        offset = end;
    }
    return chunks.toOwnedSlice(allocator);
}

test "split respects the outbound size" {
    const chunks = try split(std.testing.allocator, "abcdef", 2);
    defer {
        for (chunks) |chunk| std.testing.allocator.free(chunk);
        std.testing.allocator.free(chunks);
    }
    try std.testing.expectEqual(@as(usize, 3), chunks.len);
    try std.testing.expectEqualStrings("ab", chunks[0]);
}

test "rate limit waits for the interval" {
    var box = Outbox.init(std.testing.allocator, 8, 500);
    defer box.deinit();
    try box.enqueue(.{ .kind = .c2c, .user_openid = "u1", .message_id = "m1" }, "hello");
    try std.testing.expect(box.ready(0));
    const item = box.pop().?;
    defer freeItem(std.testing.allocator, item);
    box.markSent(1000);
    try box.enqueue(.{ .kind = .c2c, .user_openid = "u1", .message_id = "m2" }, "again");
    try std.testing.expect(!box.ready(1200));
    try std.testing.expect(box.ready(1500));
}
