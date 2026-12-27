//! C2C and group message routing plus the command dispatcher.

const std = @import("std");
const Allocator = std.mem.Allocator;
const ports = @import("ports.zig");
const session_mod = @import("session.zig");
const events = @import("runtime/events.zig");
const clock_mod = @import("runtime/clock.zig");
const aggregate = @import("trpg/aggregate.zig");
const timers_mod = @import("runtime/timers.zig");
const deliberation_mod = @import("runtime/thinking.zig");
const log_mod = @import("runtime/log.zig");
const decide_mod = @import("trpg/decide.zig");
const tool_tree = @import("trpg/tools.zig");
const trpg_core = @import("trpg_core");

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
    deliberation: ?*deliberation_mod.Store = null,
    event_log: ?*log_mod.Log = null,
    model_calls: *u32,
    tools: ?*tool_tree.Store = null,
    crash_point: CrashPoint = .none,
};

pub const CrashPoint = enum {
    none,
    after_resolve,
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
        if (!game.paused and pendingNarration(game)) {
            return finishRound(ctx, conv, game);
        }
        if (!game.paused and game.phase == .action_collection) {
            try ctx.games.rememberMessage(game, message.message_id);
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
        return rollTool(ctx, key, if (parsed.args.len == 0) "1d20" else parsed.args);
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
        return switch (try ctx.games.join(game, actor)) {
            .joined => ctx.allocator.dupe(u8, "joined"),
            .full => ctx.allocator.dupe(u8, "table full"),
            .invalid_id => ctx.allocator.dupe(u8, "invalid player"),
            .closed => ctx.allocator.dupe(u8, "cannot join"),
        };
    }
    if (std.mem.eql(u8, parsed.name, "begin")) {
        if (!std.mem.eql(u8, game.host_id, actor)) return ctx.allocator.dupe(u8, "host only");
        const next_round = game.round_id + 1;
        const next_deadline = ctx.clock.nowMs() + ctx.games.action_timeout_ms;
        _ = try ctx.timers.arm(game.key, next_deadline, next_round);
        const began = ctx.games.begin(game, ctx.clock) catch |err| {
            ctx.timers.cancel(game.key, next_round);
            return err;
        };
        if (!began) {
            ctx.timers.cancel(game.key, next_round);
            return ctx.allocator.dupe(u8, "cannot begin");
        }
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
        ctx.timers.cancel(game.key, game.round_id);
        return ctx.allocator.dupe(u8, "trpg stopped");
    }
    if (std.mem.eql(u8, parsed.name, "delete")) {
        if (!ctx.persist_delete) return ctx.allocator.dupe(u8, "delete disabled");
        return ctx.allocator.dupe(u8, "confirm delete");
    }
    return ctx.content.render(ctx.allocator, .copy_unknown_command, "/trpg", ctx.bot_name);
}

fn startGame(ctx: *Context, conv: *session_mod.Session, key: []const u8, actor: []const u8, scenario_arg: []const u8) ![]u8 {
    const requested = if (scenario_arg.len == 0) "lantern-watch" else scenario_arg;
    if (!ctx.engines.scenarios.known(requested)) {
        return ctx.content.render(ctx.allocator, .copy_unknown_command, requested, ctx.bot_name);
    }
    const scenario_id = @import("trpg/engine.zig").canonicalScenario(requested);
    const start = ctx.engines.scenarios.startScene(scenario_id) orelse "gate";
    if (!decide_mod.characterIdOk(actor)) return ctx.allocator.dupe(u8, "invalid player");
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
            const forked = ctx.games.forkFrom(game, actor) catch |err| switch (err) {
                error.PendingRound => return ctx.allocator.dupe(u8, "cannot fork"),
                else => |e| return e,
            };
            ctx.timers.cancel(game.key, game.round_id);
            if (forked.phase == .action_collection) {
                forked.deadline_ms = ctx.clock.nowMs() + ctx.games.action_timeout_ms;
                forked.round_id = if (forked.round_id == 0) 1 else forked.round_id;
                _ = try ctx.timers.arm(forked.key, forked.deadline_ms, forked.round_id);
            }
            try ctx.sessions.recordActiveGame(conv, forked.key);
            ctx.sessions.checkpoint(conv);
            return std.fmt.allocPrint(ctx.allocator, "forked {s}", .{forked.key});
        },
        .switch_game => {
            const next = ctx.games.get(target) orelse return ctx.allocator.dupe(u8, "unknown game");
            game.paused = true;
            ctx.timers.cancel(game.key, game.round_id);
            next.paused = false;
            if (next.phase == .action_collection or pendingNarration(next)) {
                _ = try ctx.timers.arm(next.key, next.deadline_ms, next.round_id);
            }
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

fn pendingNarration(game: *const aggregate.Game) bool {
    return game.committed and (game.phase == .resolution or game.phase == .narration);
}

fn expireIfNeeded(ctx: *Context, conv: *session_mod.Session, key: []const u8) !void {
    const game = ctx.games.getByChannel(key, conv.active_game_id) orelse return;
    if (pendingNarration(game)) return;
    const reply = try finishTimeout(ctx, conv, key) orelse return;
    ctx.allocator.free(reply);
}

pub fn finishTimeout(ctx: *Context, conv: *session_mod.Session, key: []const u8) !?[]u8 {
    const game = ctx.games.getByChannel(key, conv.active_game_id) orelse return null;
    return finishGameTimeout(ctx, conv, game);
}

pub fn finishGameTimeout(ctx: *Context, conv: *session_mod.Session, game: *aggregate.Game) !?[]u8 {
    if (game.paused) return null;
    if (pendingNarration(game)) return try finishRound(ctx, conv, game);
    if (!aggregate.Store.timeoutDue(game, ctx.clock)) return null;
    return try finishRound(ctx, conv, game);
}

fn finishRound(ctx: *Context, conv: *session_mod.Session, game: *aggregate.Game) ![]u8 {
    const previous_round = game.round_id;
    const turn_key = try deliberation_mod.turnKey(ctx.allocator, game.channel_key, game.key, "round");
    defer ctx.allocator.free(turn_key);
    try recordDeliberation(ctx, conv, turn_key, .observe, game.last_resolution);
    if (ctx.tools) |tools| {
        const lore = try tool_tree.lookup(tools, "world/lore", game.scenario_id);
        try recordDeliberation(ctx, conv, turn_key, .tool_lookup, lore);
    }
    try runNarrativeDeliberation(ctx, game);
    if (ctx.deliberation) |store| {
        if (store.completedKind(turn_key, .adjudication_proposal) == null) {
            try ctx.games.interpret(game, ctx.model);
            try recordDeliberation(ctx, conv, turn_key, .adjudication_proposal, "interpreted");
        }
    } else {
        try ctx.games.interpret(game, ctx.model);
    }
    if (!game.committed) try ctx.games.resolve(game, ctx.clock);
    if (ctx.crash_point == .after_resolve) return error.SimulatedCrash;
    const reply = try ctx.games.narrate(game, ctx.engines, ctx.model);
    errdefer ctx.allocator.free(reply);
    try recordDeliberation(ctx, conv, turn_key, .narration_plan, reply);
    try ctx.sessions.appendAssistant(conv, reply);
    ctx.sessions.checkpoint(conv);
    if (game.phase == .narration) {
        const next_deadline = ctx.clock.nowMs() + ctx.games.action_timeout_ms;
        const next_round = game.round_id + 1;
        _ = try ctx.timers.arm(game.key, next_deadline, next_round);
        ctx.games.openLiveCollection(game, ctx.clock);
        ctx.timers.cancel(game.key, previous_round);
    } else if (game.phase == .action_collection) {
        _ = try ctx.timers.arm(game.key, game.deadline_ms, game.round_id);
    }
    return reply;
}

fn recordDeliberation(
    ctx: *Context,
    conv: *session_mod.Session,
    turn_key: []const u8,
    kind: deliberation_mod.Kind,
    text: []const u8,
) !void {
    if (ctx.deliberation) |store| {
        try store.recordKind(turn_key, kind, text);
        try ctx.sessions.appendDeliberation(conv, text);
        if (ctx.event_log) |event_log| {
            const payload = try std.fmt.allocPrint(ctx.allocator, "{s}\t{s}\t{s}", .{ turn_key, @tagName(kind), text });
            defer ctx.allocator.free(payload);
            _ = try event_log.append("deliberation", payload);
        }
    }
}

fn rollTool(ctx: *Context, channel_key: []const u8, expr: []const u8) ![]u8 {
    const game = ctx.games.getByChannel(channel_key, null);
    const decision = if (ctx.tools) |tools|
        try tool_tree.proposeDice(tools, ctx.games, game, expr, ctx.clock)
    else
        try decide_mod.decide(ctx.games, game, .{ .roll = expr }, ctx.clock, ctx.games.action_char_limit);
    decide_mod.apply(game, decision.event);
    if (ctx.event_log) |event_log| {
        _ = try event_log.append("tool_intent", expr);
    }
    return switch (decision.event) {
        .rolled => |rolled| std.fmt.allocPrint(ctx.allocator, "{s}={d}", .{ rolled.expr, rolled.value }),
        .rejected => |reason| ctx.allocator.dupe(u8, reason),
        .action_accepted => ctx.allocator.dupe(u8, "accepted"),
    };
}

fn chat(ctx: *Context, conv: *session_mod.Session, text: []const u8) ![]u8 {
    const prompt = try ctx.content.render(ctx.allocator, .prompt_system, "", ctx.bot_name);
    defer ctx.allocator.free(prompt);
    try ctx.sessions.appendUser(conv, text);
    const history = try ctx.sessions.modelMessages(conv, ctx.allocator);
    defer ctx.allocator.free(history);

    const turn_key = try deliberation_mod.turnKey(ctx.allocator, conv.key, "chat", text);
    defer ctx.allocator.free(turn_key);
    if (ctx.deliberation) |store| {
        if (store.completed(turn_key)) |recorded| {
            try ctx.sessions.appendAssistant(conv, recorded);
            return ctx.allocator.dupe(u8, recorded);
        }
    }

    ctx.model_calls.* += 1;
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
    if (ctx.deliberation) |store| {
        try store.record(turn_key, reply);
        try ctx.sessions.appendDeliberation(conv, reply);
        if (ctx.event_log) |event_log| {
            const payload = try std.fmt.allocPrint(ctx.allocator, "{s}\t{s}", .{ turn_key, reply });
            defer ctx.allocator.free(payload);
            _ = try event_log.append("deliberation", payload);
        }
    }
    try ctx.sessions.appendAssistant(conv, reply);
    return reply;
}

fn runNarrativeDeliberation(ctx: *Context, game: *aggregate.Game) !void {
    const engine = @import("trpg/engine.zig");
    const scenario_pack = @import("scenario_pack");
    const narrative_engine = @import("narrative_engine");
    const scenario = scenario_pack.scenarioByName(engine.canonicalScenario(game.scenario_id)) orelse return;
    var session = engine.openSession(ctx.allocator, scenario, game.scene_id) catch return;
    defer session.deinit();
    var trace = narrative_engine.deliberation.run(&session, ctx.allocator, .{ .world = .{ .lore = .{ .key = "lantern-festival" } } }) catch return;
    defer trace.deinit(ctx.allocator);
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
    const game = harness.games.getByChannel("group:g1", null).?;
    try std.testing.expect(game.deadline_ms > harness.clock.clock().nowMs());
}

test "non-empty model narration leaves a usable collection window" {
    var harness: TestHarness = undefined;
    try harness.init();
    defer harness.deinit();
    harness.model_mock.reply = "The lantern answers.";
    try startCollectingGroup(&harness, "g-live", "host", "p2");
    const first = try handle(&harness.ctx, groupMsg("m-live-a", "g-live", "host", "look around"));
    defer harness.allocator.free(first);
    try std.testing.expectEqualStrings("action recorded", first);
    const narrated = try handle(&harness.ctx, groupMsg("m-live-b", "g-live", "p2", "check the oil"));
    defer harness.allocator.free(narrated);
    try std.testing.expectEqualStrings("The lantern answers.", narrated);
    const game = harness.games.getByChannel("group:g-live", null).?;
    try std.testing.expect(game.deadline_ms > harness.clock.clock().nowMs());
    harness.clock.advance(1_000);
    const later = try handle(&harness.ctx, groupMsg("m-live-c", "g-live", "host", "wait here"));
    defer harness.allocator.free(later);
    try std.testing.expectEqualStrings("action recorded", later);
}

test "empty or failed model narration leaves a usable collection window" {
    var harness: TestHarness = undefined;
    try harness.init();
    defer harness.deinit();

    harness.model_mock.reply = "";
    try startCollectingGroup(&harness, "g-empty", "host", "p2");
    const empty_first = try handle(&harness.ctx, groupMsg("m-empty-a", "g-empty", "host", "look around"));
    defer harness.allocator.free(empty_first);
    const empty_reply = try handle(&harness.ctx, groupMsg("m-empty-b", "g-empty", "p2", "check the oil"));
    defer harness.allocator.free(empty_reply);
    try std.testing.expect(empty_reply.len > 0);
    const empty_game = harness.games.getByChannel("group:g-empty", null).?;
    try std.testing.expect(empty_game.deadline_ms > harness.clock.clock().nowMs());

    harness.model_mock.fail = error.Unavailable;
    try startCollectingGroup(&harness, "g-fail", "host", "p2");
    const fail_first = try handle(&harness.ctx, groupMsg("m-fail-a", "g-fail", "host", "look around"));
    defer harness.allocator.free(fail_first);
    const failed_reply = try handle(&harness.ctx, groupMsg("m-fail-b", "g-fail", "p2", "check the oil"));
    defer harness.allocator.free(failed_reply);
    try std.testing.expect(failed_reply.len > 0);
    const failed_game = harness.games.getByChannel("group:g-fail", null).?;
    try std.testing.expect(failed_game.deadline_ms > harness.clock.clock().nowMs());
}

fn groupMsg(message_id: []const u8, group: []const u8, member: []const u8, content: []const u8) ports.InboundMessage {
    return .{
        .kind = .group,
        .message_id = message_id,
        .content = content,
        .group_openid = group,
        .member_openid = member,
    };
}

fn startCollectingGroup(harness: *TestHarness, group: []const u8, host: []const u8, guest: []const u8) !void {
    const started = try handle(&harness.ctx, groupMsg("m-start", group, host, "/trpg start lantern"));
    defer harness.allocator.free(started);
    const joined = try handle(&harness.ctx, groupMsg("m-join", group, guest, "/trpg join"));
    defer harness.allocator.free(joined);
    const began = try handle(&harness.ctx, groupMsg("m-begin", group, host, "/trpg begin"));
    defer harness.allocator.free(began);
    try std.testing.expectEqualStrings("collecting", began);
}

test "roll commits the persisted trpg-core game" {
    var harness: TestHarness = undefined;
    try harness.init();
    defer harness.deinit();
    const started = try handle(&harness.ctx, .{
        .kind = .group,
        .message_id = "m-roll-start",
        .content = "/trpg start lantern",
        .group_openid = "g-roll",
        .member_openid = "host",
    });
    defer harness.allocator.free(started);
    const rolled = try handle(&harness.ctx, .{
        .kind = .group,
        .message_id = "m-roll",
        .content = "/roll 1d20",
        .group_openid = "g-roll",
        .member_openid = "host",
    });
    defer harness.allocator.free(rolled);
    const game = harness.games.getByChannel("group:g-roll", null).?;
    try std.testing.expectEqualStrings("1d20", game.rules.last_roll_expr);
    try std.testing.expect(game.rules.last_roll != null);
    const applied = game.rules.last_roll.?.total;
    const expected = try std.fmt.allocPrint(harness.allocator, "{s}={d}", .{ game.rules.last_roll_expr, applied });
    defer harness.allocator.free(expected);
    try std.testing.expectEqualStrings(expected, rolled);
    try std.testing.expectEqual(@as(u32, @intCast(applied)), game.recorded_roll);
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
    trpg_live: @import("trpg/engine.zig").Live = .{},
    deliberation: deliberation_mod.Store,
    tools: tool_tree.Store,
    model_calls: u32 = 0,
    ctx: Context = undefined,

    fn init(self: *TestHarness) !void {
        self.* = .{
            .allocator = std.testing.allocator,
            .sessions = session_mod.SessionStore.init(std.testing.allocator, 8),
            .games = aggregate.Store.init(std.testing.allocator, 1, 60_000, 80),
            .timers = timers_mod.Scheduler.init(std.testing.allocator),
            .pending = std.StringHashMap(PendingNav).init(std.testing.allocator),
            .deliberation = deliberation_mod.Store.init(std.testing.allocator),
            .tools = tool_tree.Store.init(std.testing.allocator),
        };
        self.ctx = .{
            .allocator = self.allocator,
            .bot_name = "qq-bot",
            .content = self.content_mock.content(),
            .model = self.model_mock.model(),
            .engines = self.trpg_live.engines(),
            .sessions = &self.sessions,
            .games = &self.games,
            .clock = self.clock.clock(),
            .timers = &self.timers,
            .pending = &self.pending,
            .deliberation = &self.deliberation,
            .model_calls = &self.model_calls,
            .tools = &self.tools,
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
        self.deliberation.deinit();
        self.tools.deinit();
    }
};

test "replayed deliberation skips a second model call" {
    var harness: TestHarness = undefined;
    try harness.init();
    defer harness.deinit();
    const first = try handle(&harness.ctx, .{
        .kind = .c2c,
        .message_id = "m-delib",
        .content = "hello",
        .user_openid = "u1",
    });
    defer harness.allocator.free(first);
    const calls = harness.model_calls;
    const second = try handle(&harness.ctx, .{
        .kind = .c2c,
        .message_id = "m-delib-2",
        .content = "hello",
        .user_openid = "u1",
    });
    defer harness.allocator.free(second);
    try std.testing.expectEqual(calls, harness.model_calls);
    try std.testing.expectEqualStrings(first, second);
}

test "biography omits gm deliberation" {
    var store = session_mod.SessionStore.init(std.testing.allocator, 8);
    defer store.deinit();
    const session = try store.open("group:g1");
    try store.appendUser(session, "hello");
    try store.appendDeliberation(session, "secret plan");
    try store.appendAssistant(session, "hi");
    const bio = try store.exportBiography(session, std.testing.allocator);
    defer std.testing.allocator.free(bio);
    try std.testing.expect(std.mem.indexOf(u8, bio, "secret plan") == null);
    const turns = try store.modelMessages(session, std.testing.allocator);
    defer std.testing.allocator.free(turns);
    for (turns) |turn| try std.testing.expect(std.mem.indexOf(u8, turn.content, "secret plan") == null);
}

test "join rejects a full table with a clear reply" {
    var harness: TestHarness = undefined;
    try harness.init();
    defer harness.deinit();
    const started = try handle(&harness.ctx, groupMsg("m-full-start", "g-full", "host", "/trpg start lantern"));
    defer harness.allocator.free(started);
    var index: u8 = 1;
    while (index < trpg_core.session.max_characters) : (index += 1) {
        var id_buf: [8]u8 = undefined;
        var msg_buf: [16]u8 = undefined;
        const id = try std.fmt.bufPrint(&id_buf, "p{d}", .{index});
        const message_id = try std.fmt.bufPrint(&msg_buf, "m-full-{d}", .{index});
        const joined = try handle(&harness.ctx, groupMsg(message_id, "g-full", id, "/trpg join"));
        defer harness.allocator.free(joined);
        try std.testing.expectEqualStrings("joined", joined);
    }
    const rejected = try handle(&harness.ctx, groupMsg("m-full-x", "g-full", "p-extra", "/trpg join"));
    defer harness.allocator.free(rejected);
    try std.testing.expectEqualStrings("table full", rejected);
    const game = harness.games.getByChannel("group:g-full", null).?;
    try std.testing.expectEqual(@as(usize, trpg_core.session.max_characters), game.players.items.len);
}

test "failed finishRound resumes narration without rerolling" {
    var harness: TestHarness = undefined;
    try harness.init();
    defer harness.deinit();
    harness.model_mock.reply = "The lantern answers.";
    try startCollectingGroup(&harness, "g-resume", "host", "p2");
    const first = try handle(&harness.ctx, groupMsg("m-resume-a", "g-resume", "host", "look around"));
    defer harness.allocator.free(first);
    harness.ctx.crash_point = .after_resolve;
    try std.testing.expectError(error.SimulatedCrash, handle(&harness.ctx, groupMsg("m-resume-b", "g-resume", "p2", "check the oil")));
    const stuck = harness.games.getByChannel("group:g-resume", null).?;
    try std.testing.expect(stuck.committed);
    try std.testing.expect(stuck.phase == .narration);
    const roll = stuck.recorded_roll;
    const rng_state = stuck.rules.rngState();
    harness.ctx.crash_point = .none;
    const resumed = try handle(&harness.ctx, groupMsg("m-resume-c", "g-resume", "host", "keep going"));
    defer harness.allocator.free(resumed);
    try std.testing.expectEqualStrings("The lantern answers.", resumed);
    const game = harness.games.getByChannel("group:g-resume", null).?;
    try std.testing.expectEqual(roll, game.recorded_roll);
    try std.testing.expectEqual(rng_state.s, game.rules.rngState().s);
    try std.testing.expect(game.phase == .action_collection);
    try std.testing.expect(game.deadline_ms > harness.clock.clock().nowMs());
    const later = try handle(&harness.ctx, groupMsg("m-resume-d", "g-resume", "host", "wait here"));
    defer harness.allocator.free(later);
    try std.testing.expectEqualStrings("action recorded", later);
}

fn liveTimerArmed(harness: *TestHarness, game_key: []const u8, round_id: u32) bool {
    for (harness.timers.timers.items) |timer| {
        if (!timer.fired and timer.round_id == round_id and std.mem.eql(u8, timer.host_key, game_key)) return true;
    }
    return false;
}

test "fork during pending narration is rejected" {
    var harness: TestHarness = undefined;
    try harness.init();
    defer harness.deinit();
    try startCollectingGroup(&harness, "g-fork-pending", "host", "p2");
    harness.ctx.crash_point = .after_resolve;
    const first = try handle(&harness.ctx, groupMsg("m-fp-a", "g-fork-pending", "host", "look around"));
    defer harness.allocator.free(first);
    try std.testing.expectError(error.SimulatedCrash, handle(&harness.ctx, groupMsg("m-fp-b", "g-fork-pending", "p2", "check the oil")));
    harness.ctx.crash_point = .none;
    const pending = harness.games.getByChannel("group:g-fork-pending", null).?;
    try std.testing.expect(pending.committed);
    try std.testing.expect(pending.phase == .narration);
    const asked = try handle(&harness.ctx, groupMsg("m-fp-fork", "g-fork-pending", "host", "/trpg fork 0"));
    defer harness.allocator.free(asked);
    try std.testing.expectEqualStrings("confirm required", asked);
    const rejected = try handle(&harness.ctx, groupMsg("m-fp-confirm", "g-fork-pending", "host", "/trpg confirm"));
    defer harness.allocator.free(rejected);
    try std.testing.expectEqualStrings("cannot fork", rejected);
    try std.testing.expect(pending.phase == .narration);
    try std.testing.expect(!pending.paused);
}

test "failed resolve keeps the collection timer armed" {
    var harness: TestHarness = undefined;
    try harness.init();
    defer harness.deinit();
    try startCollectingGroup(&harness, "g-timer", "host", "p2");
    const game = harness.games.getByChannel("group:g-timer", null).?;
    try std.testing.expect(liveTimerArmed(&harness, game.key, game.round_id));
    var long_id: [65]u8 = undefined;
    @memset(&long_id, 'x');
    try game.players.append(harness.allocator, .{ .id = try harness.allocator.dupe(u8, &long_id) });
    harness.clock.advance(60_000);
    try std.testing.expectError(error.InvalidCharacterId, handle(&harness.ctx, groupMsg("m-timer-late", "g-timer", "host", "look around")));
    try std.testing.expect(game.phase == .action_collection);
    try std.testing.expect(!game.committed);
    try std.testing.expect(liveTimerArmed(&harness, game.key, game.round_id));
    const bad = game.players.pop().?;
    harness.allocator.free(bad.id);
}

test "failed timer arm leaves narration pending" {
    var harness: TestHarness = undefined;
    try harness.init();
    defer harness.deinit();
    harness.model_mock.reply = "The lantern answers.";
    try startCollectingGroup(&harness, "g-arm", "host", "p2");
    const first = try handle(&harness.ctx, groupMsg("m-arm-a", "g-arm", "host", "look around"));
    defer harness.allocator.free(first);
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    harness.timers.allocator = failing.allocator();
    try std.testing.expectError(error.OutOfMemory, handle(&harness.ctx, groupMsg("m-arm-b", "g-arm", "p2", "check the oil")));
    harness.timers.allocator = std.testing.allocator;
    const game = harness.games.getByChannel("group:g-arm", null).?;
    try std.testing.expect(game.committed);
    try std.testing.expect(game.phase == .narration);
    try std.testing.expect(liveTimerArmed(&harness, game.key, game.round_id));
}

test "roll propagates roster errors instead of invalid dice" {
    var harness: TestHarness = undefined;
    try harness.init();
    defer harness.deinit();
    const started = try handle(&harness.ctx, groupMsg("m-roll-bad-start", "g-roll-bad", "host", "/trpg start lantern"));
    defer harness.allocator.free(started);
    const game = harness.games.getByChannel("group:g-roll-bad", null).?;
    var long_id: [65]u8 = undefined;
    @memset(&long_id, 'x');
    try game.players.append(harness.allocator, .{ .id = try harness.allocator.dupe(u8, &long_id) });
    try std.testing.expectError(error.InvalidCharacterId, handle(&harness.ctx, groupMsg("m-roll-bad", "g-roll-bad", "host", "/roll 1d20")));
    const bad = game.players.pop().?;
    harness.allocator.free(bad.id);
    const invalid = try handle(&harness.ctx, groupMsg("m-roll-invalid", "g-roll-bad", "host", "/roll 1d20xyz"));
    defer harness.allocator.free(invalid);
    try std.testing.expectEqualStrings("invalid dice", invalid);
}
