//! QQ Bot gateway payload and event parsing.
//!
//! Parsed events keep slices into the JSON arena owned by `Parsed`. Call
//! `deinit` when the event is no longer needed. Message bodies are available
//! to callers and must not be written to default logs.

const std = @import("std");

pub const Opcode = enum(i32) {
    dispatch = 0,
    heartbeat = 1,
    identify = 2,
    resume_session = 6,
    reconnect = 7,
    invalid_session = 9,
    hello = 10,
    heartbeat_ack = 11,
    http_callback_ack = 12,
    http_callback_validation = 13,
    _,
};

pub const MessageType = enum(i32) {
    text = 0,
    ark = 3,
    parallel = 101,
    chat_history = 102,
    quote = 103,
    nudge = 104,
    _,
};

pub const User = struct {
    id: ?[]const u8 = null,
    username: ?[]const u8 = null,
    avatar: ?[]const u8 = null,
    bot: ?bool = null,
    union_openid: ?[]const u8 = null,
    user_openid: ?[]const u8 = null,
    member_openid: ?[]const u8 = null,
    member_role: ?[]const u8 = null,
    member_nickname: ?[]const u8 = null,
};

pub const MessageScene = struct {
    source: ?[]const u8 = null,
    ext: []const []const u8 = &.{},
};

pub const Attachment = struct {
    url: ?[]const u8 = null,
    filename: ?[]const u8 = null,
    width: ?i32 = null,
    height: ?i32 = null,
    size: ?i64 = null,
    content_type: ?[]const u8 = null,
    voice_wav_url: ?[]const u8 = null,
    asr_refer_text: ?[]const u8 = null,
};

pub const ArkData = struct {
    prompt: ?[]const u8 = null,
    ark_type: ?[]const u8 = null,
    ark_name: ?[]const u8 = null,
    fields: ?std.json.Value = null,
};

pub const MsgElement = struct {
    msg_idx: ?[]const u8 = null,
    message_type: ?i32 = null,
    content: ?[]const u8 = null,
    attachments: []const Attachment = &.{},
    ark_data: ?ArkData = null,
    msg_elements: []const MsgElement = &.{},
};

pub const Mention = struct {
    id: ?[]const u8 = null,
    username: ?[]const u8 = null,
    bot: ?bool = null,
    member_openid: ?[]const u8 = null,
    member_role: ?[]const u8 = null,
    is_you: ?bool = null,
    scope: ?[]const u8 = null,
    member_nickname: ?[]const u8 = null,
};

pub const NudgeUser = struct {
    id: ?[]const u8 = null,
    username: ?[]const u8 = null,
    user_openid: ?[]const u8 = null,
    union_openid: ?[]const u8 = null,
    member_openid: ?[]const u8 = null,
    member_nickname: ?[]const u8 = null,
    bot: ?bool = null,
    is_you: ?bool = null,
};

pub const Nudge = struct {
    from: ?NudgeUser = null,
    to: ?NudgeUser = null,
    action: ?[]const u8 = null,
};

pub const C2cMessage = struct {
    id: []const u8,
    author: User = .{},
    content: []const u8 = "",
    timestamp: ?[]const u8 = null,
    message_type: i32 = 0,
    /// Optional inbound sequence. Live payloads may omit this field.
    msg_seq: ?i32 = null,
    message_scene: ?MessageScene = null,
    attachments: []const Attachment = &.{},
    ark_data: ?ArkData = null,
    msg_elements: []const MsgElement = &.{},
    nudge: ?Nudge = null,
};

pub const GroupMessage = struct {
    id: []const u8,
    author: User = .{},
    content: []const u8 = "",
    group_openid: []const u8,
    timestamp: ?[]const u8 = null,
    message_type: i32 = 0,
    /// Optional inbound sequence. Live payloads may omit this field.
    msg_seq: ?i32 = null,
    message_scene: ?MessageScene = null,
    attachments: []const Attachment = &.{},
    mentions: []const Mention = &.{},
    ark_data: ?ArkData = null,
    msg_elements: []const MsgElement = &.{},
    union_group_openid: ?[]const u8 = null,
    nudge: ?Nudge = null,
};

pub const FriendEvent = struct {
    timestamp: ?i64 = null,
    openid: ?[]const u8 = null,
};

pub const GroupRobotEvent = struct {
    timestamp: ?i64 = null,
    group_openid: ?[]const u8 = null,
    op_member_openid: ?[]const u8 = null,
    union_group_openid: ?[]const u8 = null,
};

pub const ValidationRequest = struct {
    plain_token: []const u8,
    event_ts: []const u8,
};

pub const UnknownDispatch = struct {
    type_name: []const u8,
    data: std.json.Value,
};

pub const Event = union(enum) {
    c2c_message_create: C2cMessage,
    group_at_message_create: GroupMessage,
    group_message_create: GroupMessage,
    friend_add: FriendEvent,
    friend_del: FriendEvent,
    c2c_msg_reject: FriendEvent,
    c2c_msg_receive: FriendEvent,
    group_add_robot: GroupRobotEvent,
    group_del_robot: GroupRobotEvent,
    unknown: UnknownDispatch,
};

pub const Payload = struct {
    id: ?[]const u8 = null,
    op: i32,
    d: std.json.Value = .null,
    s: ?i64 = null,
    t: ?[]const u8 = null,
};

pub const ParsedPayload = struct {
    arena: *std.heap.ArenaAllocator,
    payload: Payload,

    pub fn deinit(self: *ParsedPayload) void {
        const allocator = self.arena.child_allocator;
        self.arena.deinit();
        allocator.destroy(self.arena);
        self.* = undefined;
    }
};

pub const ConversationKind = enum {
    c2c,
    group,
};

/// Protocol identity for a conversation. The app owns routing and durable keys.
pub const Conversation = struct {
    kind: ConversationKind,
    id: []const u8,
};

/// Shared decode shape for Gateway Dispatch and verified Webhook Dispatch.
/// Durable dedupe stays in the application.
pub const Ingress = struct {
    event_id: ?[]const u8,
    s: ?i64,
    t: []const u8,
    chat_kind: ?ConversationKind,
    route_openid: ?[]const u8,
    speaker_openid: ?[]const u8,
    msg_id: ?[]const u8,
    msg_idx: ?[]const u8,
    msg_seq: ?i32,
};

pub const ParsedEvent = struct {
    arena: *std.heap.ArenaAllocator,
    event: Event,
    event_id: ?[]const u8,
    sequence: ?i64,
    type_name: []const u8,

    pub fn deinit(self: *ParsedEvent) void {
        const allocator = self.arena.child_allocator;
        self.arena.deinit();
        allocator.destroy(self.arena);
        self.* = undefined;
    }

    pub fn msgId(self: *const ParsedEvent) ?[]const u8 {
        return switch (self.event) {
            .c2c_message_create => |msg| msg.id,
            .group_at_message_create, .group_message_create => |msg| msg.id,
            else => null,
        };
    }

    pub fn msgIdx(self: *const ParsedEvent) ?[]const u8 {
        return switch (self.event) {
            .c2c_message_create => |msg| sceneValue(msg.message_scene, "msg_idx"),
            .group_at_message_create, .group_message_create => |msg| sceneValue(msg.message_scene, "msg_idx"),
            else => null,
        };
    }

    pub fn inboundMsgSeq(self: *const ParsedEvent) ?i32 {
        return switch (self.event) {
            .c2c_message_create => |msg| msg.msg_seq,
            .group_at_message_create, .group_message_create => |msg| msg.msg_seq,
            else => null,
        };
    }

    pub fn conversation(self: *const ParsedEvent) ?Conversation {
        return switch (self.event) {
            .c2c_message_create => |msg| if (msg.author.user_openid) |id| .{ .kind = .c2c, .id = id } else null,
            .group_at_message_create, .group_message_create => |msg| .{ .kind = .group, .id = msg.group_openid },
            .friend_add, .friend_del, .c2c_msg_reject, .c2c_msg_receive => |ev| if (ev.openid) |id| .{ .kind = .c2c, .id = id } else null,
            .group_add_robot, .group_del_robot => |ev| if (ev.group_openid) |id| .{ .kind = .group, .id = id } else null,
            .unknown => null,
        };
    }

    pub fn routeOpenId(self: *const ParsedEvent) ?[]const u8 {
        const conv = self.conversation() orelse return null;
        return conv.id;
    }

    pub fn speakerOpenId(self: *const ParsedEvent) ?[]const u8 {
        return switch (self.event) {
            .c2c_message_create => |msg| msg.author.user_openid,
            .group_at_message_create, .group_message_create => |msg| msg.author.member_openid,
            .friend_add, .friend_del, .c2c_msg_reject, .c2c_msg_receive => |ev| ev.openid,
            .group_add_robot, .group_del_robot => |ev| ev.op_member_openid,
            .unknown => null,
        };
    }

    pub fn ingress(self: *const ParsedEvent) Ingress {
        const conv = self.conversation();
        return .{
            .event_id = self.event_id,
            .s = self.sequence,
            .t = self.type_name,
            .chat_kind = if (conv) |c| c.kind else null,
            .route_openid = if (conv) |c| c.id else null,
            .speaker_openid = self.speakerOpenId(),
            .msg_id = self.msgId(),
            .msg_idx = self.msgIdx(),
            .msg_seq = self.inboundMsgSeq(),
        };
    }
};

const parse_options: std.json.ParseOptions = .{
    .ignore_unknown_fields = true,
    .allocate = .alloc_always,
};

pub fn parsePayload(allocator: std.mem.Allocator, bytes: []const u8) !ParsedPayload {
    const arena = try allocator.create(std.heap.ArenaAllocator);
    errdefer allocator.destroy(arena);
    arena.* = std.heap.ArenaAllocator.init(allocator);
    errdefer arena.deinit();

    const payload = try std.json.parseFromSliceLeaky(Payload, arena.allocator(), bytes, parse_options);
    return .{ .arena = arena, .payload = payload };
}

pub fn parseValidation(arena: std.mem.Allocator, data: std.json.Value) !ValidationRequest {
    return std.json.parseFromValueLeaky(ValidationRequest, arena, data, parse_options);
}

pub fn parseDispatch(allocator: std.mem.Allocator, payload: Payload, arena_src: std.mem.Allocator) !Event {
    _ = allocator;
    const type_name = payload.t orelse return error.MissingEventType;
    if (std.mem.eql(u8, type_name, "C2C_MESSAGE_CREATE")) {
        return .{ .c2c_message_create = try std.json.parseFromValueLeaky(C2cMessage, arena_src, payload.d, parse_options) };
    }
    if (std.mem.eql(u8, type_name, "GROUP_AT_MESSAGE_CREATE")) {
        return .{ .group_at_message_create = try std.json.parseFromValueLeaky(GroupMessage, arena_src, payload.d, parse_options) };
    }
    if (std.mem.eql(u8, type_name, "GROUP_MESSAGE_CREATE")) {
        return .{ .group_message_create = try std.json.parseFromValueLeaky(GroupMessage, arena_src, payload.d, parse_options) };
    }
    if (std.mem.eql(u8, type_name, "FRIEND_ADD")) {
        return .{ .friend_add = try std.json.parseFromValueLeaky(FriendEvent, arena_src, payload.d, parse_options) };
    }
    if (std.mem.eql(u8, type_name, "FRIEND_DEL")) {
        return .{ .friend_del = try std.json.parseFromValueLeaky(FriendEvent, arena_src, payload.d, parse_options) };
    }
    if (std.mem.eql(u8, type_name, "C2C_MSG_REJECT")) {
        return .{ .c2c_msg_reject = try std.json.parseFromValueLeaky(FriendEvent, arena_src, payload.d, parse_options) };
    }
    if (std.mem.eql(u8, type_name, "C2C_MSG_RECEIVE")) {
        return .{ .c2c_msg_receive = try std.json.parseFromValueLeaky(FriendEvent, arena_src, payload.d, parse_options) };
    }
    if (std.mem.eql(u8, type_name, "GROUP_ADD_ROBOT")) {
        return .{ .group_add_robot = try std.json.parseFromValueLeaky(GroupRobotEvent, arena_src, payload.d, parse_options) };
    }
    if (std.mem.eql(u8, type_name, "GROUP_DEL_ROBOT")) {
        return .{ .group_del_robot = try std.json.parseFromValueLeaky(GroupRobotEvent, arena_src, payload.d, parse_options) };
    }
    return .{ .unknown = .{ .type_name = type_name, .data = payload.d } };
}

pub fn parseEvent(allocator: std.mem.Allocator, bytes: []const u8) !ParsedEvent {
    var parsed = try parsePayload(allocator, bytes);
    errdefer parsed.deinit();
    if (parsed.payload.op != @backingInt(Opcode.dispatch)) return error.NotDispatch;
    const event = try parseDispatch(allocator, parsed.payload, parsed.arena.allocator());
    const type_name = parsed.payload.t orelse return error.MissingEventType;
    return .{
        .arena = parsed.arena,
        .event = event,
        .event_id = parsed.payload.id,
        .sequence = parsed.payload.s,
        .type_name = type_name,
    };
}

pub fn sceneValue(scene: ?MessageScene, key: []const u8) ?[]const u8 {
    const ext = (scene orelse return null).ext;
    for (ext) |entry| {
        if (std.mem.startsWith(u8, entry, key) and entry.len > key.len and entry[key.len] == '=') {
            return entry[key.len + 1 ..];
        }
    }
    return null;
}

test "parse C2C text event" {
    const bytes =
        \\{"id":"evt-1","op":0,"s":7,"t":"C2C_MESSAGE_CREATE","d":{"id":"ROBOT1.0_abc","author":{"id":"USER","user_openid":"USER","username":"","bot":false},"content":"hello","message_type":0,"message_scene":{"source":"default","ext":["msg_idx=REFIDX_1=="]},"timestamp":"2026-07-21T10:00:00+08:00"}}
    ;
    var parsed = try parseEvent(std.testing.allocator, bytes);
    defer parsed.deinit();
    try std.testing.expectEqualStrings("evt-1", parsed.event_id.?);
    try std.testing.expectEqual(@as(?i64, 7), parsed.sequence);
    const msg = parsed.event.c2c_message_create;
    try std.testing.expectEqualStrings("ROBOT1.0_abc", msg.id);
    try std.testing.expectEqualStrings("USER", msg.author.user_openid.?);
    try std.testing.expectEqualStrings("hello", msg.content);
    try std.testing.expectEqualStrings("REFIDX_1==", sceneValue(msg.message_scene, "msg_idx").?);
    try std.testing.expectEqualStrings("ROBOT1.0_abc", parsed.msgId().?);
    try std.testing.expectEqualStrings("REFIDX_1==", parsed.msgIdx().?);
    try std.testing.expectEqualStrings("USER", parsed.conversation().?.id);
    const inbound = parsed.ingress();
    try std.testing.expectEqualStrings("C2C_MESSAGE_CREATE", inbound.t);
    try std.testing.expect(inbound.chat_kind.? == .c2c);
    try std.testing.expectEqualStrings("USER", inbound.route_openid.?);
    try std.testing.expectEqualStrings("USER", inbound.speaker_openid.?);
    try std.testing.expect(inbound.msg_seq == null);
}

test "parse group at message" {
    const bytes =
        \\{"id":"evt-2","op":0,"t":"GROUP_AT_MESSAGE_CREATE","d":{"id":"ROBOT1.0_g","author":{"member_openid":"MEM","member_role":"member","username":"Ming"},"content":"/weather","group_openid":"GROUP","message_type":0,"mentions":[{"member_openid":"OTHER","scope":"single"}]}}
    ;
    var parsed = try parseEvent(std.testing.allocator, bytes);
    defer parsed.deinit();
    const msg = parsed.event.group_at_message_create;
    try std.testing.expectEqualStrings("GROUP", msg.group_openid);
    try std.testing.expectEqualStrings("/weather", msg.content);
    try std.testing.expectEqualStrings("MEM", msg.author.member_openid.?);
    try std.testing.expectEqual(@as(usize, 1), msg.mentions.len);
    const inbound = parsed.ingress();
    try std.testing.expect(inbound.chat_kind.? == .group);
    try std.testing.expectEqualStrings("GROUP", inbound.route_openid.?);
    try std.testing.expectEqualStrings("MEM", inbound.speaker_openid.?);
    try std.testing.expect(!std.mem.eql(u8, inbound.route_openid.?, inbound.speaker_openid.?));
}

test "optional inbound msg_seq is recorded when present" {
    const bytes =
        \\{"id":"evt-seq","op":0,"s":9,"t":"C2C_MESSAGE_CREATE","d":{"id":"m-seq","content":"hi","msg_seq":4,"author":{"user_openid":"U1"}}}
    ;
    var parsed = try parseEvent(std.testing.allocator, bytes);
    defer parsed.deinit();
    try std.testing.expectEqual(@as(?i32, 4), parsed.inboundMsgSeq());
    try std.testing.expectEqual(@as(?i32, 4), parsed.ingress().msg_seq);
}

test "parse group full message and unknown event" {
    const group =
        \\{"op":0,"t":"GROUP_MESSAGE_CREATE","d":{"id":"m","content":"hi","group_openid":"G"}}
    ;
    var parsed_group = try parseEvent(std.testing.allocator, group);
    defer parsed_group.deinit();
    try std.testing.expectEqualStrings("hi", parsed_group.event.group_message_create.content);

    const unknown =
        \\{"op":0,"t":"GROUP_BOT_RECV_SCOPE_CHANGE","d":{"group_openid":"G"}}
    ;
    var parsed_unknown = try parseEvent(std.testing.allocator, unknown);
    defer parsed_unknown.deinit();
    try std.testing.expectEqualStrings("GROUP_BOT_RECV_SCOPE_CHANGE", parsed_unknown.event.unknown.type_name);
}

test "parse validation payload" {
    const bytes =
        \\{"d":{"plain_token":"Arq0D5A61EgUu4OxUvOp","event_ts":"1725442341"},"op":13}
    ;
    var parsed = try parsePayload(std.testing.allocator, bytes);
    defer parsed.deinit();
    try std.testing.expectEqual(@as(i32, 13), parsed.payload.op);
    const req = try parseValidation(parsed.arena.allocator(), parsed.payload.d);
    try std.testing.expectEqualStrings("Arq0D5A61EgUu4OxUvOp", req.plain_token);
    try std.testing.expectEqualStrings("1725442341", req.event_ts);
}

test "parse quote and nudge fields" {
    const quote =
        \\{"op":0,"t":"C2C_MESSAGE_CREATE","d":{"id":"q","content":"thanks","message_type":103,"msg_elements":[{"msg_idx":"REF","message_type":103,"content":"quoted"}],"message_scene":{"ext":["ref_msg_idx=REF","msg_idx=NEW"]}}}
    ;
    var parsed_quote = try parseEvent(std.testing.allocator, quote);
    defer parsed_quote.deinit();
    const q = parsed_quote.event.c2c_message_create;
    try std.testing.expectEqual(@as(i32, 103), q.message_type);
    try std.testing.expectEqualStrings("quoted", q.msg_elements[0].content.?);

    const nudge =
        \\{"op":0,"t":"C2C_MESSAGE_CREATE","d":{"id":"n","content":"nudge","message_type":104,"nudge":{"from":{"user_openid":"U"},"to":{"user_openid":"B"},"action":"nudge"}}}
    ;
    var parsed_nudge = try parseEvent(std.testing.allocator, nudge);
    defer parsed_nudge.deinit();
    try std.testing.expectEqualStrings("nudge", parsed_nudge.event.c2c_message_create.nudge.?.action.?);
}

test "reject dispatch without type and non-dispatch parseEvent" {
    try std.testing.expectError(error.NotDispatch, parseEvent(std.testing.allocator, "{\"op\":13,\"d\":{}}"));
    var parsed = try parsePayload(std.testing.allocator, "{\"op\":0,\"d\":{}}");
    defer parsed.deinit();
    try std.testing.expectError(error.MissingEventType, parseDispatch(std.testing.allocator, parsed.payload, parsed.arena.allocator()));
}

test "parser rejects malformed and truncated JSON" {
    if (parsePayload(std.testing.allocator, "{")) |parsed| {
        var owned = parsed;
        owned.deinit();
        return error.TestUnexpectedSuccess;
    } else |_| {}
    if (parseEvent(std.testing.allocator, "{\"op\":0,\"t\":\"C2C_MESSAGE_CREATE\"")) |parsed| {
        var owned = parsed;
        owned.deinit();
        return error.TestUnexpectedSuccess;
    } else |_| {}
    if (parsePayload(std.testing.allocator, "not-json")) |parsed| {
        var owned = parsed;
        owned.deinit();
        return error.TestUnexpectedSuccess;
    } else |_| {}
}

test "C2C without user_openid has no conversation route" {
    const bytes =
        \\{"id":"evt-c2c","op":0,"t":"C2C_MESSAGE_CREATE","d":{"id":"m1","content":"hi","author":{"username":"x"}}}
    ;
    var parsed = try parseEvent(std.testing.allocator, bytes);
    defer parsed.deinit();
    try std.testing.expect(parsed.conversation() == null);
    try std.testing.expect(parsed.routeOpenId() == null);
    try std.testing.expect(parsed.speakerOpenId() == null);
}

test "group payload missing group_openid is rejected" {
    const bytes =
        \\{"id":"evt-g","op":0,"t":"GROUP_AT_MESSAGE_CREATE","d":{"id":"m2","content":"hi","author":{"member_openid":"MEM"}}}
    ;
    try std.testing.expectError(error.MissingField, parseEvent(std.testing.allocator, bytes));
}

test "same id string stays isolated across C2C and group" {
    const c2c =
        \\{"id":"evt-a","op":0,"t":"C2C_MESSAGE_CREATE","d":{"id":"m","content":"hi","author":{"user_openid":"SAME"}}}
    ;
    const group =
        \\{"id":"evt-b","op":0,"t":"GROUP_AT_MESSAGE_CREATE","d":{"id":"m","content":"hi","group_openid":"SAME","author":{"member_openid":"SAME"}}}
    ;
    var parsed_c2c = try parseEvent(std.testing.allocator, c2c);
    defer parsed_c2c.deinit();
    var parsed_group = try parseEvent(std.testing.allocator, group);
    defer parsed_group.deinit();
    try std.testing.expect(parsed_c2c.conversation().?.kind == .c2c);
    try std.testing.expect(parsed_group.conversation().?.kind == .group);
    try std.testing.expectEqualStrings("SAME", parsed_c2c.routeOpenId().?);
    try std.testing.expectEqualStrings("SAME", parsed_group.routeOpenId().?);
    try std.testing.expectEqualStrings("SAME", parsed_group.speakerOpenId().?);
}

test "msg_idx is distinct from ref_msg_idx" {
    const bytes =
        \\{"op":0,"t":"C2C_MESSAGE_CREATE","d":{"id":"q","content":"thanks","message_scene":{"ext":["ref_msg_idx=REF","msg_idx=NEW"]}}}
    ;
    var parsed = try parseEvent(std.testing.allocator, bytes);
    defer parsed.deinit();
    try std.testing.expectEqualStrings("NEW", parsed.msgIdx().?);
    try std.testing.expectEqualStrings("REF", sceneValue(parsed.event.c2c_message_create.message_scene, "ref_msg_idx").?);
}
