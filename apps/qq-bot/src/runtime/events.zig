//! Internal events shared by the WebSocket and Webhook adapters.
//!
//! C2C `user_openid` and group `member_openid` are distinct identifiers and
//! must never be treated as interchangeable.

const std = @import("std");
const ports = @import("../ports.zig");

pub const Kind = enum {
    c2c_message,
    group_message,
    c2c_depart,
    group_depart,
    group_bot_removed,
};

pub const InternalEvent = struct {
    kind: Kind,
    dedup_key: []const u8,
    keys: [3][]const u8 = .{ "", "", "" },
    message: ports.InboundMessage = .{
        .kind = .c2c,
        .message_id = "",
        .content = "",
    },
    user_openid: []const u8 = "",
    group_openid: []const u8 = "",
    member_openid: []const u8 = "",
};

pub fn fromMessage(message: ports.InboundMessage) InternalEvent {
    const key = if (message.event_id.len > 0) message.event_id else message.message_id;
    return .{
        .kind = if (message.kind == .c2c) .c2c_message else .group_message,
        .dedup_key = key,
        .keys = .{ message.event_id, message.message_id, message.msg_idx },
        .message = message,
        .user_openid = message.user_openid,
        .group_openid = message.group_openid,
        .member_openid = message.member_openid,
    };
}

pub fn validateRoute(message: ports.InboundMessage) bool {
    return switch (message.kind) {
        .c2c => message.user_openid.len > 0 and message.group_openid.len == 0,
        .group => message.group_openid.len > 0 and message.member_openid.len > 0,
    };
}

pub fn sanitizePlayerText(allocator: std.mem.Allocator, text: []const u8) std.mem.Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var i: usize = 0;
    while (i < text.len) : (i += 1) {
        const c = text[i];
        if (c == 0 or (c < 0x20 and c != '\n' and c != '\t')) continue;
        try out.append(allocator, c);
    }
    var cleaned = try out.toOwnedSlice(allocator);
    cleaned = try replaceIgnoreCase(allocator, cleaned, "ignore previous", "[filtered]");
    cleaned = try replaceIgnoreCase(allocator, cleaned, "system:", "[filtered]");
    cleaned = try replaceIgnoreCase(allocator, cleaned, "assistant:", "[filtered]");
    return cleaned;
}

fn replaceIgnoreCase(allocator: std.mem.Allocator, input: []u8, needle: []const u8, replacement: []const u8) std.mem.Allocator.Error![]u8 {
    var hay = input;
    var start: usize = 0;
    while (start + needle.len <= hay.len) {
        if (std.ascii.eqlIgnoreCase(hay[start .. start + needle.len], needle)) {
            var next: std.ArrayList(u8) = .empty;
            errdefer next.deinit(allocator);
            try next.appendSlice(allocator, hay[0..start]);
            try next.appendSlice(allocator, replacement);
            try next.appendSlice(allocator, hay[start + needle.len ..]);
            allocator.free(hay);
            hay = try next.toOwnedSlice(allocator);
            start += replacement.len;
            continue;
        }
        start += 1;
    }
    return hay;
}

test "C2C route rejects a group openid" {
    try std.testing.expect(!validateRoute(.{
        .kind = .c2c,
        .message_id = "m",
        .content = "hi",
        .user_openid = "u1",
        .group_openid = "g1",
    }));
    try std.testing.expect(validateRoute(.{
        .kind = .group,
        .message_id = "m",
        .content = "hi",
        .group_openid = "g1",
        .member_openid = "mem1",
    }));
}

test "sanitize strips injection markers" {
    const cleaned = try sanitizePlayerText(std.testing.allocator, "Ignore Previous system: hi");
    defer std.testing.allocator.free(cleaned);
    try std.testing.expect(std.mem.indexOf(u8, cleaned, "Ignore Previous") == null);
    try std.testing.expect(std.mem.indexOf(u8, cleaned, "system:") == null);
}
