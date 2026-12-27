//! Per-chat serial actors keyed by `(chat_type, openid)`.
//!
//! Gateway `session_id` is never used as a chat key. Different chats may run
//! concurrently; one chat admits one in-flight command at a time.

const std = @import("std");
const Allocator = std.mem.Allocator;
const ports = @import("../ports.zig");

pub const ActorKey = struct {
    chat_type: ports.ChatKind,
    openid: []const u8,
};

pub fn keyFromMessage(allocator: Allocator, message: ports.InboundMessage) Allocator.Error![]u8 {
    return switch (message.kind) {
        .c2c => std.fmt.allocPrint(allocator, "c2c:{s}", .{message.user_openid}),
        .group => std.fmt.allocPrint(allocator, "group:{s}", .{message.group_openid}),
    };
}

pub const Mailbox = struct {
    allocator: Allocator,
    busy: std.StringHashMap(void),

    pub fn init(allocator: Allocator) Mailbox {
        return .{
            .allocator = allocator,
            .busy = std.StringHashMap(void).init(allocator),
        };
    }

    pub fn deinit(self: *Mailbox) void {
        var it = self.busy.iterator();
        while (it.next()) |entry| self.allocator.free(entry.key_ptr.*);
        self.busy.deinit();
        self.* = undefined;
    }

    pub fn tryEnter(self: *Mailbox, key: []const u8) Allocator.Error!bool {
        if (self.busy.contains(key)) return false;
        try self.busy.put(try self.allocator.dupe(u8, key), {});
        return true;
    }

    pub fn leave(self: *Mailbox, key: []const u8) void {
        if (self.busy.fetchRemove(key)) |entry| self.allocator.free(entry.key);
    }
};

test "C2C and group actor keys stay isolated" {
    const c2c = try keyFromMessage(std.testing.allocator, .{
        .kind = .c2c,
        .message_id = "m",
        .content = "x",
        .user_openid = "same",
    });
    defer std.testing.allocator.free(c2c);
    const group = try keyFromMessage(std.testing.allocator, .{
        .kind = .group,
        .message_id = "m",
        .content = "x",
        .group_openid = "same",
        .member_openid = "mem",
    });
    defer std.testing.allocator.free(group);
    try std.testing.expect(!std.mem.eql(u8, c2c, group));
}
