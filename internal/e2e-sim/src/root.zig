//! Offline end-to-end harness for qq-bot.
//!
//! This package owns loopback QQ Gateway/REST mocks, a scripted DeepSeek
//! mock, a virtual clock, and full-loop tests. Runtime packages and
//! apps/qq-bot must not import this module.
//!
//! Live QQ and DeepSeek behavior is UNVERIFIED. Tests bind 127.0.0.1 only.

const std = @import("std");

pub const clock = @import("clock.zig");
pub const net = @import("net.zig");
pub const qq_mock = @import("qq_mock.zig");
pub const deepseek_mock = @import("deepseek_mock.zig");
pub const fixture = @import("fixture.zig");
pub const history = @import("history.zig");
pub const webhook = @import("webhook.zig");
pub const harness = @import("harness.zig");

pub const live_behavior_unverified = true;

test {
    std.testing.refAllDecls(@This());
    _ = clock;
    _ = net;
    _ = qq_mock;
    _ = deepseek_mock;
    _ = fixture;
    _ = history;
    _ = webhook;
    _ = harness;
}

test "foundation runtime packages remain importable stubs or later APIs" {
    const qq_api = @import("qq_api");
    const deepseek_pkg = @import("deepseek");
    const bot_content = @import("bot_content");
    const qq_bot = @import("qq_bot");
    if (@hasDecl(qq_api, "package_name")) {
        try std.testing.expectEqualStrings("qq-api", qq_api.package_name);
    }
    if (@hasDecl(deepseek_pkg, "package_name")) {
        try std.testing.expectEqualStrings("deepseek", deepseek_pkg.package_name);
    }
    if (@hasDecl(bot_content, "package_name")) {
        try std.testing.expectEqualStrings("bot-content", bot_content.package_name);
    }
    _ = qq_bot;
    try std.testing.expect(live_behavior_unverified);
}

test "published qq-api types and fixtures parse credential-free samples" {
    const qq_api = @import("qq_api");
    if (!@hasDecl(qq_api, "parseEvent") or !@hasDecl(qq_api, "fixtures")) return;

    var c2c = try qq_api.parseEvent(std.testing.allocator, qq_api.fixtures.c2c_message_create);
    defer c2c.deinit();
    const c2c_msg: qq_api.C2cMessage = c2c.event.c2c_message_create;
    try std.testing.expectEqualStrings("ROBOT1.0_c2c", c2c_msg.id);
    try std.testing.expectEqualStrings("hello", c2c_msg.content);
    try std.testing.expectEqualStrings("evt-c2c", c2c.event_id.?);
    try std.testing.expectEqualStrings("REFIDX_C2C", c2c.msgIdx().?);
    const c2c_conv = c2c.conversation().?;
    try std.testing.expect(c2c_conv.kind == .c2c);
    try std.testing.expectEqualStrings("USEROPENID", c2c_conv.id);

    var group = try qq_api.parseEvent(std.testing.allocator, qq_api.fixtures.group_at_message_create);
    defer group.deinit();
    const group_msg: qq_api.GroupMessage = group.event.group_at_message_create;
    try std.testing.expectEqualStrings("GROUPOPENID", group_msg.group_openid);
    try std.testing.expectEqualStrings("MEMBEROPENID", group_msg.author.member_openid.?);
    const group_conv = group.conversation().?;
    try std.testing.expect(group_conv.kind == .group);

    var seq: qq_api.ReplySeq = .{};
    try std.testing.expectEqual(@as(i32, 1), seq.next());
    try std.testing.expectEqual(@as(i32, 2), seq.next());

    const hello = try qq_api.gateway.parseHello(std.testing.allocator, qq_api.fixtures.gateway_hello);
    try std.testing.expectEqual(@as(u32, 45000), hello.heartbeat_interval);

    var ready = try qq_api.parsePayload(std.testing.allocator, qq_api.fixtures.gateway_ready);
    defer ready.deinit();
    try std.testing.expectEqualStrings("READY", ready.payload.t.?);

    var validation = try qq_api.parsePayload(std.testing.allocator, qq_api.fixtures.webhook_validation);
    defer validation.deinit();
    try std.testing.expectEqual(@as(i32, 13), validation.payload.op);

    _ = qq_api.ParsedEvent;
    _ = qq_api.Gateway;
    _ = qq_api.WebhookConfig;
    _ = qq_api.WebhookRequest;
    _ = qq_api.WebhookResponse;
}
