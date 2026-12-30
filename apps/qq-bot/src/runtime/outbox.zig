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
    retries: u32 = 0,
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

    pub fn peek(self: *Outbox) ?*Item {
        if (self.items.items.len == 0) return null;
        return &self.items.items[0];
    }

    pub fn encode(self: *Outbox, allocator: Allocator) Allocator.Error![]u8 {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(allocator);
        try out.print(allocator, "L {d}\n", .{self.last_send_ms});
        var seqs = self.next_seq.iterator();
        while (seqs.next()) |entry| {
            try out.appendSlice(allocator, "S ");
            try appendEscaped(allocator, &out, entry.key_ptr.*);
            try out.print(allocator, " {d}\n", .{entry.value_ptr.*});
        }
        for (self.items.items) |item| {
            try out.appendSlice(allocator, "I ");
            try out.appendSlice(allocator, if (item.target.kind == .c2c) "c2c " else "group ");
            try out.print(allocator, "{d} ", .{item.msg_seq});
            try appendEscaped(allocator, &out, item.user_openid_owned);
            try out.append(allocator, '\t');
            try appendEscaped(allocator, &out, item.group_openid_owned);
            try out.append(allocator, '\t');
            try appendEscaped(allocator, &out, item.message_id_owned);
            try out.append(allocator, '\t');
            try appendEscaped(allocator, &out, item.content);
            try out.append(allocator, '\t');
            try out.print(allocator, "{d}", .{item.retries});
            try out.append(allocator, '\n');
        }
        return out.toOwnedSlice(allocator);
    }

    pub fn load(self: *Outbox, bytes: []const u8) Allocator.Error!void {
        var lines = std.mem.splitScalar(u8, bytes, '\n');
        while (lines.next()) |line| {
            if (line.len < 2) continue;
            if (std.mem.startsWith(u8, line, "L ")) {
                self.last_send_ms = std.fmt.parseInt(i64, line[2..], 10) catch 0;
                continue;
            }
            if (std.mem.startsWith(u8, line, "S ")) {
                const rest = line[2..];
                const space = std.mem.lastIndexOfScalar(u8, rest, ' ') orelse continue;
                const msg_id = try unescape(self.allocator, rest[0..space]);
                errdefer self.allocator.free(msg_id);
                const seq = std.fmt.parseInt(i32, rest[space + 1 ..], 10) catch 2;
                try self.next_seq.put(msg_id, seq);
                continue;
            }
            if (!std.mem.startsWith(u8, line, "I ")) continue;
            var fields = std.mem.splitScalar(u8, line[2..], '\t');
            const head = fields.next() orelse continue;
            const group = try unescape(self.allocator, fields.next() orelse "");
            errdefer self.allocator.free(group);
            const msg_id = try unescape(self.allocator, fields.next() orelse "");
            errdefer self.allocator.free(msg_id);
            const content = try unescape(self.allocator, fields.next() orelse "");
            errdefer self.allocator.free(content);
            const retries = std.fmt.parseInt(u32, fields.rest(), 10) catch 0;
            var head_parts = std.mem.splitScalar(u8, head, ' ');
            const kind_name = head_parts.next() orelse continue;
            const seq = std.fmt.parseInt(i32, head_parts.next() orelse "1", 10) catch 1;
            const user = try unescape(self.allocator, head_parts.rest());
            errdefer self.allocator.free(user);
            try self.items.append(self.allocator, .{
                .target = .{
                    .kind = if (std.mem.eql(u8, kind_name, "group")) .group else .c2c,
                    .user_openid = user,
                    .group_openid = group,
                    .message_id = msg_id,
                },
                .user_openid_owned = user,
                .group_openid_owned = group,
                .message_id_owned = msg_id,
                .content = content,
                .msg_seq = seq,
                .retries = retries,
            });
        }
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

fn appendEscaped(allocator: Allocator, out: *std.ArrayList(u8), text: []const u8) Allocator.Error!void {
    for (text) |c| {
        switch (c) {
            '\\' => try out.appendSlice(allocator, "\\\\"),
            '\n' => try out.appendSlice(allocator, "\\n"),
            '\t' => try out.appendSlice(allocator, "\\t"),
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
            try out.append(allocator, if (text[i] == 'n') '\n' else if (text[i] == 't') '\t' else text[i]);
        } else {
            try out.append(allocator, text[i]);
        }
    }
    return out.toOwnedSlice(allocator);
}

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

test "outbox snapshot restores pending seq" {
    var box = Outbox.init(std.testing.allocator, 8, 0);
    defer box.deinit();
    try box.enqueue(.{ .kind = .c2c, .user_openid = "u1", .message_id = "m1" }, "hello");
    const encoded = try box.encode(std.testing.allocator);
    defer std.testing.allocator.free(encoded);
    var restored = Outbox.init(std.testing.allocator, 8, 0);
    defer restored.deinit();
    try restored.load(encoded);
    try std.testing.expectEqual(@as(usize, 1), restored.items.items.len);
    try std.testing.expectEqual(@as(i32, 1), restored.items.items[0].msg_seq);
    try std.testing.expectEqualStrings("hello", restored.items.items[0].content);
    try std.testing.expectEqual(@as(u32, 0), restored.items.items[0].retries);
}

test "outbox snapshot restores retry count" {
    var box = Outbox.init(std.testing.allocator, 8, 0);
    defer box.deinit();
    try box.enqueue(.{ .kind = .c2c, .user_openid = "u1", .message_id = "m1" }, "hello");
    box.items.items[0].retries = 2;
    const encoded = try box.encode(std.testing.allocator);
    defer std.testing.allocator.free(encoded);
    var restored = Outbox.init(std.testing.allocator, 8, 0);
    defer restored.deinit();
    try restored.load(encoded);
    try std.testing.expectEqual(@as(u32, 2), restored.items.items[0].retries);
    try std.testing.expectEqual(@as(i32, 1), restored.items.items[0].msg_seq);
}

test "outbox load keeps a snapshot without a retry field" {
    var box = Outbox.init(std.testing.allocator, 8, 0);
    defer box.deinit();
    try box.load("L 0\nI c2c 1 u1\t\tm1\thello\n");
    try std.testing.expectEqual(@as(usize, 1), box.items.items.len);
    try std.testing.expectEqual(@as(u32, 0), box.items.items[0].retries);
    try std.testing.expectEqualStrings("hello", box.items.items[0].content);
}
