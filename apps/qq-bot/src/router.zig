//! C2C and group message routing plus the command dispatcher.

const std = @import("std");
const Allocator = std.mem.Allocator;
const ports = @import("ports.zig");
const session_mod = @import("session.zig");
const events = @import("runtime/events.zig");
const clock_mod = @import("runtime/clock.zig");
const aggregate = @import("trpg/aggregate.zig");
const timers_mod = @import("runtime/timers.zig");

pub const PendingNav = struct {
    kind: enum { fork, switch_game },
    actor_id: []u8,
    target: []u8,
};

pub const Context = struct {
    allocator: Allocator,
    bot_name: []const u8,
    content: ports.Content,
    model: ports.Model,
    engines: ports.Engines,
    sessions: *session_mod.SessionStore,
    games: *aggregate.Store,
    clock: clock_mod.Clock,
    timers: *timers_mod.Scheduler,
    pending: *std.StringHashMap(PendingNav),
    log_message_bodies: bool = false,
    persist_delete: bool = false,
};

pub fn handle(ctx: *Context, message: ports.InboundMessage) ![]u8 {
    if (!events.validateRoute(message)) {
        return ctx.content.render(ctx.allocator, .copy_unsupported_message, "", ctx.bot_name);
    }
    const cleaned = try events.sanitizePlayerText(ctx.allocator, message.content);
    defer ctx.allocator.free(cleaned);
    const text = std.mem.trim(u8, cleaned, " \t\r\n");
    if (text.len == 0) {
        return ctx.content.render(ctx.allocator, .copy_empty_message, "", ctx.bot_name);
    }

    const key = try session_mod.SessionStore.conversationKey(ctx.allocator, message);
    defer ctx.allocator.free(key);
    const conv = try ctx.sessions.open(key);
    try expireIfNeeded(ctx, conv, key);

    if (text[0] == '/') {
        return dispatch(ctx, conv, message, key, text);
    }
    if (ctx.games.getByChannel(key, conv.active_game_id)) |game| {
        if (!game.paused and game.phase == .action_collection) {
            return collectAction(ctx, conv, game, message, text);
        }
    }
    return chat(ctx, conv, text);
}

fn dispatch(
    ctx: *Context,
    conv: *session_mod.Session,
    message: ports.InboundMessage,
    key: []const u8,
    text: []const u8,
) ![]u8 {
    const parsed = parseCommand(text);
    if (std.mem.eql(u8, parsed.name, "/help")) {
        return ctx.content.render(ctx.allocator, .copy_help, "", ctx.bot_name);
    }
    if (std.mem.eql(u8, parsed.name, "/roll")) {
        return ctx.engines.trpg.roll(ctx.allocator, if (parsed.args.len == 0) "1d20" else parsed.args);
    }
    if (std.mem.eql(u8, parsed.name, "/scene")) {
        const game = ctx.games.getByChannel(key, conv.active_game_id) orelse {
            return ctx.content.render(ctx.allocator, .copy_unsupported_message, "", ctx.bot_name);
        };
        return std.fmt.allocPrint(ctx.allocator, "{s}:{s}", .{ game.scenario_id, game.scene_id });
    }
    if (std.mem.eql(u8, parsed.name, "/trpg")) {
        return trpgCommand(ctx, conv, message, key, parsed.args);
    }
    return ctx.content.render(ctx.allocator, .copy_unknown_command, parsed.name, ctx.bot_name);
}

const Command = struct { name: []const u8, args: []const u8 };

fn parseCommand(text: []const u8) Command {
    const trimmed = std.mem.trim(u8, text, " \t");
    if (std.mem.indexOfScalar(u8, trimmed, ' ')) |idx| {
        return .{ .name = trimmed[0..idx], .args = std.mem.trim(u8, trimmed[idx + 1 ..], " \t") };
    }
    return .{ .name = trimmed, .args = "" };
}

fn trpgCommand(
    ctx: *Context,
    conv: *session_mod.Session,
    message: ports.InboundMessage,
    key: []const u8,
    args: []const u8,
) ![]u8 {
    const parsed = parseCommand(if (args.len == 0) "help" else args);
    const actor = session_mod.SessionStore.actorId(message);
    if (std.mem.eql(u8, parsed.name, "help")) {
        return ctx.content.render(ctx.allocator, .copy_help, "", ctx.bot_name);
    }
    if (std.mem.eql(u8, parsed.name, "start")) {
        return startGame(ctx, conv, key, actor, parsed.args);
    }
    const game = ctx.games.getByChannel(key, conv.active_game_id) orelse {
        return ctx.content.render(ctx.allocator, .copy_unsupported_message, "", ctx.bot_name);
    };
    if (std.mem.eql(u8, parsed.name, "join")) {
        _ = try ctx.games.join(game, actor);
        return ctx.allocator.dupe(u8, "joined");
    }
    if (std.mem.eql(u8, parsed.name, "begin")) {
        if (!std.mem.eql(u8, game.host_id, actor)) return ctx.allocator.dupe(u8, "host only");
        if (!ctx.games.begin(game, ctx.clock)) return ctx.allocator.dupe(u8, "cannot begin");
        _ = try ctx.timers.arm(key, game.deadline_ms, game.round_id);
        ctx.sessions.checkpoint(conv);
        return ctx.allocator.dupe(u8, "collecting");
    }
    if (std.mem.eql(u8, parsed.name, "leave")) {
        ctx.games.depart(game, actor);
        return ctx.allocator.dupe(u8, "left");
    }
    if (std.mem.eql(u8, parsed.name, "host")) {
        if (!ctx.games.transferHost(game, actor, parsed.args)) return ctx.allocator.dupe(u8, "host only");
        return ctx.allocator.dupe(u8, "host changed");
    }
    if (std.mem.eql(u8, parsed.name, "history")) {
        return ctx.sessions.viewHistory(conv, ctx.allocator);
    }
    if (std.mem.eql(u8, parsed.name, "fork")) {
        return requestNav(ctx, conv, message, key, game, actor, .fork, parsed.args);
    }
    if (std.mem.eql(u8, parsed.name, "switch")) {
        return requestNav(ctx, conv, message, key, game, actor, .switch_game, parsed.args);
    }
    if (std.mem.eql(u8, parsed.name, "confirm")) {
        return confirmNav(ctx, conv, key, actor);
    }
    if (std.mem.eql(u8, parsed.name, "stop")) {
        if (!std.mem.eql(u8, game.host_id, actor)) return ctx.allocator.dupe(u8, "host only");
        game.phase = .ending;
        ctx.timers.cancel(key, game.round_id);
        return ctx.allocator.dupe(u8, "trpg stopped");
    }
    if (std.mem.eql(u8, parsed.name, "delete")) {
        if (!ctx.persist_delete) return ctx.allocator.dupe(u8, "delete disabled");
        return ctx.allocator.dupe(u8, "confirm delete");
    }
    return ctx.content.render(ctx.allocator, .copy_unknown_command, "/trpg", ctx.bot_name);
}

fn startGame(ctx: *Context, conv: *session_mod.Session, key: []const u8, actor: []const u8, scenario_arg: []const u8) ![]u8 {
    const scenario_id = if (scenario_arg.len == 0) "lantern" else scenario_arg;
    if (!ctx.engines.scenarios.known(scenario_id)) {
        return ctx.content.render(ctx.allocator, .copy_unknown_command, scenario_id, ctx.bot_name);
    }
    const start = ctx.engines.scenarios.startScene(scenario_id) orelse "gate";
    const game = try ctx.games.start(key, scenario_id, actor, start);
    try ctx.sessions.recordActiveGame(conv, game.key);
    ctx.sessions.checkpoint(conv);
    return std.fmt.allocPrint(ctx.allocator, "lobby {s}", .{game.key});
}

fn requestNav(
    ctx: *Context,
    conv: *session_mod.Session,
    message: ports.InboundMessage,
    key: []const u8,
    game: *aggregate.Game,
    actor: []const u8,
    kind: @FieldType(PendingNav, "kind"),
    target: []const u8,
) ![]u8 {
    if (message.kind == .group and !std.mem.eql(u8, game.host_id, actor)) {
        return ctx.allocator.dupe(u8, "host only");
    }
    if (message.kind == .group) {
        try putPending(ctx, key, kind, actor, target);
        return ctx.allocator.dupe(u8, "confirm required");
    }
    return applyNav(ctx, conv, key, actor, kind, target);
}

fn confirmNav(ctx: *Context, conv: *session_mod.Session, key: []const u8, actor: []const u8) ![]u8 {
    const pending = ctx.pending.get(key) orelse return ctx.allocator.dupe(u8, "nothing to confirm");
    if (!std.mem.eql(u8, pending.actor_id, actor)) return ctx.allocator.dupe(u8, "host only");
    const reply = try applyNav(ctx, conv, key, actor, pending.kind, pending.target);
    clearPending(ctx, key);
    return reply;
}

fn applyNav(
    ctx: *Context,
    conv: *session_mod.Session,
    key: []const u8,
    actor: []const u8,
    kind: @FieldType(PendingNav, "kind"),
    target: []const u8,
) ![]u8 {
    const game = ctx.games.getByChannel(key, conv.active_game_id) orelse {
        return ctx.allocator.dupe(u8, "no game");
    };
    switch (kind) {
        .fork => {
            const checkpoint_id = std.fmt.parseInt(u64, target, 10) catch 0;
            if (checkpoint_id != 0 and !conv.tree.isCheckpoint(checkpoint_id)) {
                return ctx.allocator.dupe(u8, "need checkpoint");
            }
            const forked = try ctx.games.forkFrom(game, actor);
            try ctx.sessions.recordActiveGame(conv, forked.key);
            ctx.sessions.checkpoint(conv);
            return std.fmt.allocPrint(ctx.allocator, "forked {s}", .{forked.key});
        },
        .switch_game => {
            const next = ctx.games.get(target) orelse return ctx.allocator.dupe(u8, "unknown game");
            game.paused = true;
            next.paused = false;
            try ctx.sessions.recordActiveGame(conv, next.key);
            return std.fmt.allocPrint(ctx.allocator, "switched {s}", .{next.key});
        },
    }
}

fn collectAction(
    ctx: *Context,
    conv: *session_mod.Session,
    game: *aggregate.Game,
    message: ports.InboundMessage,
    text: []const u8,
) ![]u8 {
    const actor = session_mod.SessionStore.actorId(message);
    const submitted = try ctx.games.submitAction(game, actor, text, ctx.clock);
    switch (submitted) {
        .too_long => return ctx.allocator.dupe(u8, "action too long"),
        .late => return finishRound(ctx, conv, game),
        .not_collecting, .unknown_player => return ctx.allocator.dupe(u8, "not collecting"),
        .accepted => {},
    }
    if (aggregate.Store.allSubmitted(game) or aggregate.Store.timeoutDue(game, ctx.clock)) {
        return finishRound(ctx, conv, game);
    }
    return ctx.allocator.dupe(u8, "action recorded");
}

fn expireIfNeeded(ctx: *Context, conv: *session_mod.Session, key: []const u8) !void {
    const game = ctx.games.getByChannel(key, conv.active_game_id) orelse return;
    if (!aggregate.Store.timeoutDue(game, ctx.clock)) return;
    const reply = try finishRound(ctx, conv, game);
    ctx.allocator.free(reply);
}

fn finishRound(ctx: *Context, conv: *session_mod.Session, game: *aggregate.Game) ![]u8 {
    ctx.timers.cancel(game.channel_key, game.round_id);
    try ctx.games.interpret(game, ctx.model);
    try ctx.games.resolve(game, ctx.engines);
    const reply = try ctx.games.narrate(game, ctx.engines, ctx.model);
    errdefer ctx.allocator.free(reply);
    try ctx.sessions.appendAssistant(conv, reply);
    ctx.sessions.checkpoint(conv);
    if (game.phase != .ending) {
        _ = ctx.games.begin(game, ctx.clock);
        _ = try ctx.timers.arm(game.channel_key, game.deadline_ms, game.round_id);
    }
    return reply;
}

fn chat(ctx: *Context, conv: *session_mod.Session, text: []const u8) ![]u8 {
    const prompt = try ctx.content.render(ctx.allocator, .prompt_system, "", ctx.bot_name);
    defer ctx.allocator.free(prompt);
    try ctx.sessions.appendUser(conv, text);
    const history = try ctx.sessions.modelMessages(conv, ctx.allocator);
    defer ctx.allocator.free(history);

    const reply = ctx.model.complete(ctx.allocator, .{
        .system_text = prompt,
        .messages = history,
    }) catch |err| {
        const key: ports.ContentKey = switch (err) {
            error.Timeout => .copy_model_timeout,
            error.RateLimited => .copy_model_rate_limited,
            error.Unavailable, error.Unauthorized, error.InvalidResponse => .copy_model_unavailable,
            error.OutOfMemory => return error.OutOfMemory,
        };
        return ctx.content.render(ctx.allocator, key, "", ctx.bot_name);
    };
    errdefer ctx.allocator.free(reply);
    try ctx.sessions.appendAssistant(conv, reply);
    return reply;
}

fn putPending(ctx: *Context, key: []const u8, kind: @FieldType(PendingNav, "kind"), actor: []const u8, target: []const u8) !void {
    clearPending(ctx, key);
    try ctx.pending.put(try ctx.allocator.dupe(u8, key), .{
        .kind = kind,
        .actor_id = try ctx.allocator.dupe(u8, actor),
        .target = try ctx.allocator.dupe(u8, target),
    });
}

fn clearPending(ctx: *Context, key: []const u8) void {
    if (ctx.pending.fetchRemove(key)) |entry| {
        ctx.allocator.free(entry.key);
        ctx.allocator.free(entry.value.actor_id);
        ctx.allocator.free(entry.value.target);
    }
}

pub const MockContent = struct {
    pub fn content(self: *MockContent) ports.Content {
        return .{ .ptr = self, .renderFn = render };
    }

    fn render(_: *anyopaque, allocator: Allocator, key: ports.ContentKey, command: []const u8, bot_name: []const u8) Allocator.Error![]u8 {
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
};

pub const MockModel = struct {
    reply: []const u8 = "pong",
    fail: ?ports.ModelError = null,
    calls: u32 = 0,

    pub fn model(self: *MockModel) ports.Model {
        return .{ .ptr = self, .completeFn = complete };
    }

    fn complete(ptr: *anyopaque, allocator: Allocator, request: ports.ChatRequest) ports.ModelError![]u8 {
        const self: *MockModel = @ptrCast(@alignCast(ptr));
        self.calls += 1;
        if (self.fail) |err| return err;
        _ = request;
        return allocator.dupe(u8, self.reply);
    }
};

test "help command works for C2C and group" {
    var harness: TestHarness = undefined;
    try harness.init();
    defer harness.deinit();

    const c2c = try handle(&harness.ctx, .{
        .kind = .c2c,
        .message_id = "m1",
        .content = "/help",
        .user_openid = "u1",
    });
    defer harness.allocator.free(c2c);
    try std.testing.expectEqualStrings("help", c2c);

    const group = try handle(&harness.ctx, .{
        .kind = .group,
        .message_id = "m2",
        .content = "/help",
        .group_openid = "g1",
        .member_openid = "mem1",
    });
    defer harness.allocator.free(group);
    try std.testing.expectEqualStrings("help", group);
}

test "plain chat uses the model and stores session turns" {
    var harness: TestHarness = undefined;
    try harness.init();
    defer harness.deinit();
    const reply = try handle(&harness.ctx, .{
        .kind = .c2c,
        .message_id = "m3",
        .content = "hello",
        .user_openid = "u1",
    });
    defer harness.allocator.free(reply);
    try std.testing.expectEqualStrings("pong", reply);
    const conv = try harness.sessions.open("c2c:u1");
    const turns = try harness.sessions.modelMessages(conv, harness.allocator);
    defer harness.allocator.free(turns);
    try std.testing.expectEqual(@as(usize, 2), turns.len);
}

test "trpg start join begin and resolve a round" {
    var harness: TestHarness = undefined;
    try harness.init();
    defer harness.deinit();
    const started = try handle(&harness.ctx, .{
        .kind = .group,
        .message_id = "m4",
        .content = "/trpg start lantern",
        .group_openid = "g1",
        .member_openid = "mem1",
    });
    defer harness.allocator.free(started);
    try std.testing.expect(std.mem.indexOf(u8, started, "lobby") != null);

    const began = try handle(&harness.ctx, .{
        .kind = .group,
        .message_id = "m5",
        .content = "/trpg begin",
        .group_openid = "g1",
        .member_openid = "mem1",
    });
    defer harness.allocator.free(began);
    try std.testing.expectEqualStrings("collecting", began);

    const acted = try handle(&harness.ctx, .{
        .kind = .group,
        .message_id = "m6",
        .content = "look around",
        .group_openid = "g1",
        .member_openid = "mem1",
    });
    defer harness.allocator.free(acted);
    try std.testing.expect(acted.len > 0);
}

test "group fork requires host confirmation" {
    var harness: TestHarness = undefined;
    try harness.init();
    defer harness.deinit();
    const started = try handle(&harness.ctx, .{
        .kind = .group,
        .message_id = "m7",
        .content = "/trpg start lantern",
        .group_openid = "g1",
        .member_openid = "host",
    });
    defer harness.allocator.free(started);
    const denied = try handle(&harness.ctx, .{
        .kind = .group,
        .message_id = "m8",
        .content = "/trpg fork 1",
        .group_openid = "g1",
        .member_openid = "other",
    });
    defer harness.allocator.free(denied);
    try std.testing.expectEqualStrings("host only", denied);
    const asked = try handle(&harness.ctx, .{
        .kind = .group,
        .message_id = "m9",
        .content = "/trpg fork 1",
        .group_openid = "g1",
        .member_openid = "host",
    });
    defer harness.allocator.free(asked);
    try std.testing.expectEqualStrings("confirm required", asked);
}

const TestHarness = struct {
    allocator: Allocator,
    sessions: session_mod.SessionStore,
    games: aggregate.Store,
    clock: clock_mod.ManualClock = .{},
    timers: timers_mod.Scheduler,
    pending: std.StringHashMap(PendingNav),
    content_mock: MockContent = .{},
    model_mock: MockModel = .{},
    trpg_mock: @import("trpg/engine.zig").Mock = .{},
    ctx: Context = undefined,

    fn init(self: *TestHarness) !void {
        self.* = .{
            .allocator = std.testing.allocator,
            .sessions = session_mod.SessionStore.init(std.testing.allocator, 8),
            .games = aggregate.Store.init(std.testing.allocator, 1, 60_000, 80),
            .timers = timers_mod.Scheduler.init(std.testing.allocator),
            .pending = std.StringHashMap(PendingNav).init(std.testing.allocator),
        };
        self.ctx = .{
            .allocator = self.allocator,
            .bot_name = "qq-bot",
            .content = self.content_mock.content(),
            .model = self.model_mock.model(),
            .engines = self.trpg_mock.engines(),
            .sessions = &self.sessions,
            .games = &self.games,
            .clock = self.clock.clock(),
            .timers = &self.timers,
            .pending = &self.pending,
        };
    }

    fn deinit(self: *TestHarness) void {
        var it = self.pending.iterator();
        while (it.next()) |entry| {
            self.allocator.free(entry.key_ptr.*);
            self.allocator.free(entry.value_ptr.actor_id);
            self.allocator.free(entry.value_ptr.target);
        }
        self.pending.deinit();
        self.timers.deinit();
        self.games.deinit();
        self.sessions.deinit();
    }
};
