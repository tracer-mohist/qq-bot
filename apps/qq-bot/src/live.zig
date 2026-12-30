//! Live adapters from package public APIs onto application ports.
//!
//! QQ transport uses `packages/qq-api`. Completions use `packages/deepseek`.
//! User copy uses `packages/bot-content`.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const ports = @import("ports.zig");
const config = @import("config.zig");

const bot_content = @import("bot_content");
const deepseek = @import("deepseek");
const qq_api = @import("qq_api");

pub const Session = qq_api.Session;
pub const Gateway = qq_api.Gateway;
pub const ParsedEvent = qq_api.ParsedEvent;
pub const webhook = qq_api.webhook;

pub const ContentAdapter = struct {
    pub fn content(self: *ContentAdapter) ports.Content {
        return .{ .ptr = self, .renderFn = render };
    }

    fn render(_: *anyopaque, allocator: Allocator, key: ports.ContentKey, command: []const u8, bot_name: []const u8) Allocator.Error![]u8 {
        return switch (key) {
            .prompt_system => bot_content.format(allocator, .prompt_system, .{ .bot_name = bot_name }) catch return error.OutOfMemory,
            .copy_help => bot_content.format(allocator, .copy_help, .{}) catch return error.OutOfMemory,
            .copy_unknown_command => bot_content.format(allocator, .copy_unknown_command, .{ .command = command }) catch return error.OutOfMemory,
            .copy_empty_message => bot_content.format(allocator, .copy_empty_message, .{}) catch return error.OutOfMemory,
            .copy_model_unavailable => bot_content.format(allocator, .copy_model_unavailable, .{}) catch return error.OutOfMemory,
            .copy_model_timeout => bot_content.format(allocator, .copy_model_timeout, .{}) catch return error.OutOfMemory,
            .copy_model_rate_limited => bot_content.format(allocator, .copy_model_rate_limited, .{}) catch return error.OutOfMemory,
            .copy_internal_error => bot_content.format(allocator, .copy_internal_error, .{}) catch return error.OutOfMemory,
            .copy_unsupported_message => bot_content.format(allocator, .copy_unsupported_message, .{}) catch return error.OutOfMemory,
        };
    }
};

pub const ModelAdapter = struct {
    runtime: config.Runtime,
    client: *deepseek.Client,

    pub fn init(
        allocator: Allocator,
        io: Io,
        environ: std.process.Environ,
        runtime: config.Runtime,
    ) !ModelAdapter {
        return .{
            .runtime = runtime,
            .client = try deepseek.Client.init(allocator, io, environ, .{
                .base_url = runtime.deepseek_base_url,
            }),
        };
    }

    pub fn deinit(self: *ModelAdapter) void {
        self.client.deinit();
        self.* = undefined;
    }

    pub fn model(self: *ModelAdapter) ports.Model {
        return .{ .ptr = self, .completeFn = complete };
    }

    fn complete(ptr: *anyopaque, allocator: Allocator, request: ports.ChatRequest) ports.ModelError![]u8 {
        const self: *ModelAdapter = @ptrCast(@alignCast(ptr));
        const extra: usize = if (request.system_text.len > 0) 1 else 0;
        var mapped = try allocator.alloc(deepseek.Message, request.messages.len + extra);
        defer allocator.free(mapped);
        if (extra == 1) {
            mapped[0] = .{ .role = .system, .content = request.system_text };
        }
        for (request.messages, 0..) |message, i| {
            mapped[i + extra] = .{
                .role = switch (message.role) {
                    .system => .system,
                    .user => .user,
                    .assistant => .assistant,
                },
                .content = message.content,
            };
        }
        var completion = self.client.chatCompletions(.{
            .model = if (request.model_id.len > 0) request.model_id else self.runtime.deepseek_model,
            .messages = mapped,
            .thinking = .{ .type = .disabled },
        }) catch |err| return mapDeepseekError(err);
        defer completion.deinit();
        const choices = completion.value().choices;
        if (choices.len == 0) return error.InvalidResponse;
        const content = choices[0].message.content orelse return error.InvalidResponse;
        return allocator.dupe(u8, content);
    }
};

fn mapDeepseekError(err: anyerror) ports.ModelError {
    return switch (err) {
        error.Timeout => error.Timeout,
        error.RateLimited => error.RateLimited,
        error.Unauthorized => error.Unauthorized,
        error.OutOfMemory => error.OutOfMemory,
        else => error.Unavailable,
    };
}

pub const QqAdapter = struct {
    session: *Session,

    pub fn qq(self: *QqAdapter) ports.Qq {
        return .{ .ptr = self, .replyFn = reply };
    }

    fn reply(ptr: *anyopaque, target: ports.ReplyTarget, content: []const u8, msg_seq: i32) ports.QqError!ports.ReplyOutcome {
        const self: *QqAdapter = @ptrCast(@alignCast(ptr));
        var result = switch (target.kind) {
            .c2c => self.session.api.replyC2c(target.user_openid, target.message_id, content, msg_seq),
            .group => self.session.api.replyGroup(target.group_openid, target.message_id, content, msg_seq),
        } catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.SendFailed,
        };
        defer result.deinit();
        return replyOutcomeFromSend(result);
    }
};

fn replyOutcomeFromSend(result: qq_api.SendOutcome) ports.ReplyOutcome {
    return switch (result) {
        .sent => .{ .sent = true },
        .rejected => |api_err| .{
            .sent = false,
            .http_status = api_err.http_status,
            .err_code = api_err.err_code,
        },
    };
}

pub fn inboundFromEvent(parsed: *const ParsedEvent) ?ports.InboundMessage {
    const conv = parsed.conversation() orelse return null;
    const msg_id = parsed.msgId() orelse "";
    const msg_idx = parsed.msgIdx() orelse "";
    return switch (parsed.event) {
        .c2c_message_create => |message| .{
            .kind = .c2c,
            .message_id = msg_id,
            .content = message.content,
            .user_openid = conv.id,
            .event_id = parsed.event_id orelse "",
            .msg_idx = msg_idx,
            .inbound_msg_seq = parsed.inboundMsgSeq(),
            .sequence = parsed.sequence,
        },
        .group_at_message_create => |message| .{
            .kind = .group,
            .message_id = msg_id,
            .content = message.content,
            .group_openid = conv.id,
            .member_openid = message.author.member_openid orelse "",
            .event_id = parsed.event_id orelse "",
            .msg_idx = msg_idx,
            .inbound_msg_seq = parsed.inboundMsgSeq(),
            .sequence = parsed.sequence,
        },
        else => null,
    };
}

test "qq-api fixtures expose C2C and group identity" {
    var c2c = try qq_api.parseEvent(std.testing.allocator, qq_api.fixtures.c2c_message_create);
    defer c2c.deinit();
    const c2c_msg = inboundFromEvent(&c2c).?;
    try std.testing.expect(c2c_msg.kind == .c2c);
    try std.testing.expectEqualStrings("USEROPENID", c2c_msg.user_openid);
    try std.testing.expectEqualStrings("REFIDX_C2C", c2c_msg.msg_idx);

    var group = try qq_api.parseEvent(std.testing.allocator, qq_api.fixtures.group_at_message_create);
    defer group.deinit();
    const group_msg = inboundFromEvent(&group).?;
    try std.testing.expect(group_msg.kind == .group);
    try std.testing.expectEqualStrings("GROUPOPENID", group_msg.group_openid);
    try std.testing.expectEqualStrings("MEMBEROPENID", group_msg.member_openid);
}

test "live adapter keeps rejected SendOutcome err_code" {
    const rejected = replyOutcomeFromSend(.{
        .rejected = .{ .http_status = 200, .err_code = 40054005 },
    });
    try std.testing.expect(!rejected.sent);
    try std.testing.expectEqual(@as(u16, 200), rejected.http_status);
    try std.testing.expectEqual(@as(?i64, 40054005), rejected.err_code);

    const missing = replyOutcomeFromSend(.{
        .rejected = .{ .http_status = 429 },
    });
    try std.testing.expect(!missing.sent);
    try std.testing.expectEqual(@as(u16, 429), missing.http_status);
    try std.testing.expect(missing.err_code == null);
}

test "content adapter renders bot-content keys" {
    var adapter = ContentAdapter{};
    const help = try adapter.content().render(std.testing.allocator, .copy_help, "", "qq-bot");
    defer std.testing.allocator.free(help);
    try std.testing.expect(help.len > 0);
}
