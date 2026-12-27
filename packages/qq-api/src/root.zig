//! QQ Bot API v2 protocol layer.
//!
//! This package speaks the QQ HTTP APIs, WebSocket gateway, and optional
//! webhook callbacks. It does not depend on DeepSeek, bot content, the
//! application, or repo-check.

const std = @import("std");

pub const sign = @import("sign.zig");
pub const event = @import("event.zig");
pub const token = @import("token.zig");
pub const rest = @import("rest.zig");
pub const webhook = @import("webhook.zig");
pub const gateway = @import("gateway.zig");
pub const fixtures = @import("fixtures.zig");

pub const package_name = "qq-api";
pub const default_api_base = token.default_api_base;

/// Typed surface for `apps/qq-bot` and `internal/e2e-sim`.
pub const Credentials = token.Credentials;
pub const Opcode = event.Opcode;
pub const MessageType = event.MessageType;
pub const User = event.User;
pub const MessageScene = event.MessageScene;
pub const C2cMessage = event.C2cMessage;
pub const GroupMessage = event.GroupMessage;
pub const ParsedEvent = event.ParsedEvent;
pub const ParsedPayload = event.ParsedPayload;
pub const Conversation = event.Conversation;
pub const ConversationKind = event.ConversationKind;
pub const Ingress = event.Ingress;
pub const OutgoingMessage = rest.OutgoingMessage;
pub const StreamChunk = rest.StreamChunk;
pub const SendResult = rest.SendResult;
pub const SendOutcome = rest.SendOutcome;
pub const ApiError = rest.ApiError;
pub const ReplySeq = rest.ReplySeq;
pub const Gateway = gateway.Gateway;
pub const GatewayOptions = gateway.Options;
pub const CloseAction = gateway.CloseAction;
pub const classifyClose = gateway.classifyClose;
pub const WebhookConfig = webhook.Config;
pub const WebhookRequest = webhook.Request;
pub const WebhookResponse = webhook.Response;

pub const parseEvent = event.parseEvent;
pub const parsePayload = event.parsePayload;
pub const sceneValue = event.sceneValue;
pub const credentialsFromMap = token.credentialsFromMap;
pub const redact = token.redact;

/// Session owns the HTTP client and token cache used for REST calls.
/// `init` returns a heap-allocated session so interior pointers stay valid.
pub const Session = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    http: std.http.Client,
    tokens: token.Manager,
    api: rest.Client,

    pub fn create(
        allocator: std.mem.Allocator,
        io: std.Io,
        credentials: token.Credentials,
        api_base: []const u8,
    ) !*Session {
        const session = try allocator.create(Session);
        errdefer allocator.destroy(session);
        session.* = .{
            .allocator = allocator,
            .io = io,
            .http = .{ .allocator = allocator, .io = io },
            .tokens = undefined,
            .api = undefined,
        };
        session.tokens = .{
            .allocator = allocator,
            .io = io,
            .http = &session.http,
            .api_base = api_base,
            .credentials = credentials,
        };
        session.api = .{
            .allocator = allocator,
            .io = io,
            .http = &session.http,
            .tokens = &session.tokens,
            .api_base = api_base,
        };
        return session;
    }

    pub fn destroy(self: *Session) void {
        const allocator = self.allocator;
        self.tokens.deinit();
        self.http.deinit();
        allocator.destroy(self);
    }
};

test "package root is named" {
    try std.testing.expectEqualStrings("qq-api", package_name);
}

test "typed fixtures expose C2C and group identity fields" {
    var c2c = try parseEvent(std.testing.allocator, fixtures.c2c_message_create);
    defer c2c.deinit();
    try std.testing.expectEqualStrings("evt-c2c", c2c.event_id.?);
    try std.testing.expectEqual(@as(?i64, 2), c2c.sequence);
    try std.testing.expectEqualStrings("ROBOT1.0_c2c", c2c.msgId().?);
    try std.testing.expectEqualStrings("REFIDX_C2C", c2c.msgIdx().?);
    const c2c_conv = c2c.conversation().?;
    try std.testing.expect(c2c_conv.kind == .c2c);
    try std.testing.expectEqualStrings("USEROPENID", c2c_conv.id);
    try std.testing.expectEqualStrings("USEROPENID", c2c.ingress().speaker_openid.?);
    try std.testing.expectEqualStrings("C2C_MESSAGE_CREATE", c2c.ingress().t);

    var group = try parseEvent(std.testing.allocator, fixtures.group_at_message_create);
    defer group.deinit();
    try std.testing.expectEqualStrings("evt-group", group.event_id.?);
    try std.testing.expectEqual(@as(?i64, 3), group.sequence);
    try std.testing.expectEqualStrings("ROBOT1.0_grp", group.msgId().?);
    try std.testing.expectEqualStrings("REFIDX_GRP", group.msgIdx().?);
    const group_conv = group.conversation().?;
    try std.testing.expect(group_conv.kind == .group);
    try std.testing.expectEqualStrings("GROUPOPENID", group_conv.id);
    try std.testing.expectEqualStrings("MEMBEROPENID", group.ingress().speaker_openid.?);
    try std.testing.expectEqualStrings("GROUP_AT_MESSAGE_CREATE", group.ingress().t);
}

test "typed fixtures parse token gateway webhook and REST samples" {
    const tok = try token.parseTokenResponse(std.testing.allocator, fixtures.token_ok);
    defer {
        std.crypto.secureZero(u8, tok.access_token);
        std.testing.allocator.free(tok.access_token);
    }
    try std.testing.expectEqualStrings("tok_fixture", tok.access_token);
    try std.testing.expectError(error.TokenRejected, token.parseTokenResponse(std.testing.allocator, fixtures.token_rejected));

    const hello = try gateway.parseHello(std.testing.allocator, fixtures.gateway_hello);
    try std.testing.expectEqual(@as(u32, 45000), hello.heartbeat_interval);

    var ready = try parsePayload(std.testing.allocator, fixtures.gateway_ready);
    defer ready.deinit();
    try std.testing.expectEqualStrings("READY", ready.payload.t.?);
    try std.testing.expectEqual(@as(?i64, 1), ready.payload.s);

    var validation = try parsePayload(std.testing.allocator, fixtures.webhook_validation);
    defer validation.deinit();
    const req = try event.parseValidation(validation.arena.allocator(), validation.payload.d);
    try std.testing.expectEqualStrings("Arq0D5A61EgUu4OxUvOp", req.plain_token);

    var sent = try rest.parseSendResult(std.testing.allocator, fixtures.rest_send_ok);
    defer sent.deinit();
    try std.testing.expectEqualStrings("ROBOT1.0_ok", sent.result.id);
    var expired = rest.parseApiError(std.testing.allocator, 200, fixtures.rest_token_expired).?;
    defer expired.deinit();
    try std.testing.expectEqual(@as(?i64, 40011027), expired.err_code);
    try std.testing.expectEqualStrings("trace-fixture", expired.trace_id.?);
}

test {
    std.testing.refAllDecls(@This());
    _ = sign;
    _ = event;
    _ = token;
    _ = rest;
    _ = webhook;
    _ = gateway;
    _ = fixtures;
}
