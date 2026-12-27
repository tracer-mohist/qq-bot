//! Live adapters from package public APIs onto application ports.
//!
//! QQ transport uses `packages/qq-api`. Completions use `packages/deepseek`.
//! User copy uses `packages/bot-content`. While those packages are still
//! stubs on main, this file supplies compile-time stand-ins so the app loop
//! can build. TRPG packages stay behind mocks until those libraries land.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const ports = @import("ports.zig");
const config = @import("config.zig");

const bot_content = @import("bot_content");
const deepseek = @import("deepseek");
const qq_api = @import("qq_api");

pub const api_ready = @hasDecl(qq_api, "Session");
pub const content_ready = @hasDecl(bot_content, "format");
pub const model_ready = @hasDecl(deepseek, "Client");

pub const Session = if (api_ready) qq_api.Session else StubSession;
pub const Gateway = if (api_ready) qq_api.Gateway else StubGateway;
pub const ParsedEvent = if (api_ready) qq_api.ParsedEvent else StubParsedEvent;

pub const ContentAdapter = struct {
    pub fn content(self: *ContentAdapter) ports.Content {
        return .{ .ptr = self, .renderFn = render };
    }

    fn render(_: *anyopaque, allocator: Allocator, key: ports.ContentKey, command: []const u8, bot_name: []const u8) Allocator.Error![]u8 {
        if (comptime !content_ready) {
            return switch (key) {
                .prompt_system => std.fmt.allocPrint(allocator, "You are {s}.", .{bot_name}),
                .copy_help => allocator.dupe(u8, "help"),
                .copy_unknown_command => std.fmt.allocPrint(allocator, "unknown {s}", .{command}),
                .copy_empty_message => allocator.dupe(u8, "empty"),
                .copy_model_unavailable => allocator.dupe(u8, "unavailable"),
                .copy_model_timeout => allocator.dupe(u8, "timeout"),
                .copy_model_rate_limited => allocator.dupe(u8, "rate"),
                .copy_internal_error => allocator.dupe(u8, "internal"),
                .copy_unsupported_message => allocator.dupe(u8, "unsupported"),
            };
        }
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

pub const ModelAdapter = if (model_ready) RealModelAdapter else StubModelAdapter;

const RealModelAdapter = struct {
    runtime: config.Runtime,
    client: deepseek.Client,

    pub fn init(
        allocator: Allocator,
        io: Io,
        environ: std.process.Environ,
        runtime: config.Runtime,
    ) !RealModelAdapter {
        return .{
            .runtime = runtime,
            .client = try deepseek.Client.init(allocator, io, environ, .{
                .base_url = runtime.deepseek_base_url,
            }),
        };
    }

    pub fn deinit(self: *RealModelAdapter) void {
        self.client.deinit();
        self.* = undefined;
    }

    pub fn model(self: *RealModelAdapter) ports.Model {
        return .{ .ptr = self, .completeFn = complete };
    }

    fn complete(ptr: *anyopaque, allocator: Allocator, request: ports.ChatRequest) ports.ModelError![]u8 {
        const self: *RealModelAdapter = @ptrCast(@alignCast(ptr));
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

const StubModelAdapter = struct {
    runtime: config.Runtime,

    pub fn init(
        allocator: Allocator,
        io: Io,
        environ: std.process.Environ,
        runtime: config.Runtime,
    ) !StubModelAdapter {
        _ = allocator;
        _ = io;
        _ = environ;
        return .{ .runtime = runtime };
    }

    pub fn deinit(self: *StubModelAdapter) void {
        self.* = undefined;
    }

    pub fn model(self: *StubModelAdapter) ports.Model {
        return .{ .ptr = self, .completeFn = complete };
    }

    fn complete(_: *anyopaque, _: Allocator, _: ports.ChatRequest) ports.ModelError![]u8 {
        return error.Unavailable;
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

    fn reply(ptr: *anyopaque, target: ports.ReplyTarget, content: []const u8, msg_seq: i32) ports.QqError!void {
        const self: *QqAdapter = @ptrCast(@alignCast(ptr));
        if (comptime !api_ready) return error.SendFailed;
        var result = switch (target.kind) {
            .c2c => self.session.api.replyC2c(target.user_openid, target.message_id, content, msg_seq),
            .group => self.session.api.replyGroup(target.group_openid, target.message_id, content, msg_seq),
        } catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.SendFailed,
        };
        result.deinit();
    }
};

pub fn inboundFromEvent(parsed: *const ParsedEvent) ?ports.InboundMessage {
    if (comptime !api_ready) return null;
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

const StubSession = struct {
    allocator: Allocator,
    http: u8 = 0,
    tokens: u8 = 0,

    pub fn create(allocator: Allocator, io: Io, credentials: anytype, api_base: []const u8) !*StubSession {
        _ = io;
        _ = credentials;
        _ = api_base;
        const session = try allocator.create(StubSession);
        session.* = .{ .allocator = allocator };
        return session;
    }

    pub fn destroy(self: *StubSession) void {
        const allocator = self.allocator;
        allocator.destroy(self);
    }
};

const StubGateway = struct {
    allocator: Allocator,
    io: Io,
    http: *u8,
    tokens: *u8,
    api_base: []const u8,
    options: StubGatewayOptions,
    session_id: ?[]u8 = null,
    last_seq: ?i64 = null,

    pub fn deinit(self: *StubGateway) void {
        if (self.session_id) |sid| self.allocator.free(sid);
        self.* = undefined;
    }

    pub fn run(self: *StubGateway) !void {
        _ = self;
        return error.PackagesUnavailable;
    }
};

const StubGatewayOptions = struct {
    intents: u32 = 0,
    shard: [2]u32 = .{ 0, 1 },
    handler: *const fn (ctx: ?*anyopaque, parsed: *StubParsedEvent) void,
    handler_ctx: ?*anyopaque = null,
};

const StubParsedEvent = struct {
    event_id: ?[]const u8 = null,
    sequence: ?i64 = null,

    pub fn deinit(self: *StubParsedEvent) void {
        self.* = undefined;
    }
};

pub const webhook = if (api_ready) qq_api.webhook else StubWebhook;

const StubWebhook = struct {
    pub const Server = struct {
        pub fn listen(
            allocator: Allocator,
            io: Io,
            config_value: anytype,
            bind: []const u8,
            port: u16,
        ) !Server {
            _ = allocator;
            _ = io;
            _ = config_value;
            _ = bind;
            _ = port;
            return error.PackagesUnavailable;
        }

        pub fn stop(self: *Server) void {
            _ = self;
        }

        pub fn serve(self: *Server) void {
            _ = self;
        }
    };
};

test "qq-api fixtures expose C2C and group identity" {
    if (comptime !api_ready) return error.SkipZigTest;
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

test "content adapter renders bot-content keys" {
    var adapter = ContentAdapter{};
    const help = try adapter.content().render(std.testing.allocator, .copy_help, "", "qq-bot");
    defer std.testing.allocator.free(help);
    try std.testing.expect(help.len > 0);
}
