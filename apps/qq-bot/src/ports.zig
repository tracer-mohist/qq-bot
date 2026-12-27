//! Application ports for QQ, DeepSeek, content, and TRPG engines.
//!
//! Live adapters bind these ports to package APIs when those packages export
//! the intended declarations. Tests bind local mock fixtures.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const ChatKind = enum {
    c2c,
    group,
};

pub const InboundMessage = struct {
    kind: ChatKind,
    message_id: []const u8,
    content: []const u8,
    user_openid: []const u8 = "",
    group_openid: []const u8 = "",
    member_openid: []const u8 = "",
    event_id: []const u8 = "",
    msg_idx: []const u8 = "",
    inbound_msg_seq: ?i32 = null,
    sequence: ?i64 = null,
};

pub const ReplyTarget = struct {
    kind: ChatKind,
    user_openid: []const u8 = "",
    group_openid: []const u8 = "",
    message_id: []const u8,
};

pub const ModelError = error{
    Timeout,
    RateLimited,
    Unavailable,
    Unauthorized,
    InvalidResponse,
} || Allocator.Error;

pub const QqError = error{
    AuthFailed,
    GatewayFailed,
    SendFailed,
    VerifyFailed,
    InvalidPayload,
} || Allocator.Error;

pub const ContentKey = enum {
    prompt_system,
    copy_help,
    copy_unknown_command,
    copy_empty_message,
    copy_model_unavailable,
    copy_model_timeout,
    copy_model_rate_limited,
    copy_internal_error,
    copy_unsupported_message,
};

pub const Content = struct {
    ptr: *anyopaque,
    renderFn: *const fn (ptr: *anyopaque, allocator: Allocator, key: ContentKey, command: []const u8, bot_name: []const u8) Allocator.Error![]u8,

    pub fn render(
        self: Content,
        allocator: Allocator,
        key: ContentKey,
        command: []const u8,
        bot_name: []const u8,
    ) Allocator.Error![]u8 {
        return self.renderFn(self.ptr, allocator, key, command, bot_name);
    }
};

pub const ChatRequest = struct {
    model_id: []const u8 = "",
    system_text: []const u8 = "",
    messages: []const ChatTurn,
    timeout_ms: u32 = 0,
};

/// Narrow provider seam used by turn code. Production binds to DeepSeek.
pub const ChatProvider = struct {
    ptr: *anyopaque,
    completeFn: *const fn (ptr: *anyopaque, allocator: Allocator, request: ChatRequest) ModelError![]u8,

    pub fn complete(self: ChatProvider, allocator: Allocator, request: ChatRequest) ModelError![]u8 {
        return self.completeFn(self.ptr, allocator, request);
    }
};

pub const Model = ChatProvider;

pub const ChatTurn = struct {
    role: Role,
    content: []const u8,

    pub const Role = enum { system, user, assistant };
};

pub const Qq = struct {
    ptr: *anyopaque,
    replyFn: *const fn (ptr: *anyopaque, target: ReplyTarget, content: []const u8, msg_seq: i32) QqError!void,

    pub fn reply(self: Qq, target: ReplyTarget, content: []const u8, msg_seq: i32) QqError!void {
        return self.replyFn(self.ptr, target, content, msg_seq);
    }
};

pub const NarrativeRequest = struct {
    scenario_id: []const u8,
    scene_id: []const u8,
    player_text: []const u8,
    last_roll: []const u8 = "",
};

pub const NarrativeResult = struct {
    scene_id: []u8,
    reply: []u8,

    pub fn deinit(self: *NarrativeResult, allocator: Allocator) void {
        allocator.free(self.scene_id);
        allocator.free(self.reply);
        self.* = undefined;
    }
};

/// Intended `packages/trpg-core` surface used by the app:
/// `roll(allocator, expr) -> []u8` and `check(skill, dc)`.
pub const TrpgCore = struct {
    ptr: *anyopaque,
    rollFn: *const fn (ptr: *anyopaque, allocator: Allocator, expr: []const u8) Allocator.Error![]u8,

    pub fn roll(self: TrpgCore, allocator: Allocator, expr: []const u8) Allocator.Error![]u8 {
        return self.rollFn(self.ptr, allocator, expr);
    }
};

/// Intended `packages/scenario-pack` surface:
/// `load(id) -> Scenario` with a start scene.
pub const ScenarioPack = struct {
    ptr: *anyopaque,
    startSceneFn: *const fn (ptr: *anyopaque, scenario_id: []const u8) ?[]const u8,
    knownFn: *const fn (ptr: *anyopaque, scenario_id: []const u8) bool,

    pub fn startScene(self: ScenarioPack, scenario_id: []const u8) ?[]const u8 {
        return self.startSceneFn(self.ptr, scenario_id);
    }

    pub fn known(self: ScenarioPack, scenario_id: []const u8) bool {
        return self.knownFn(self.ptr, scenario_id);
    }
};

/// Intended `packages/narrative-engine` surface:
/// `advance(request) -> NarrativeResult`.
pub const Narrative = struct {
    ptr: *anyopaque,
    advanceFn: *const fn (ptr: *anyopaque, allocator: Allocator, request: NarrativeRequest) Allocator.Error!NarrativeResult,

    pub fn advance(self: Narrative, allocator: Allocator, request: NarrativeRequest) Allocator.Error!NarrativeResult {
        return self.advanceFn(self.ptr, allocator, request);
    }
};

pub const Engines = struct {
    trpg: TrpgCore,
    scenarios: ScenarioPack,
    narrative: Narrative,
};
