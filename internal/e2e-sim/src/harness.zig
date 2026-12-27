//! Offline harness that starts loopback mocks and drives fixture actors.

const std = @import("std");
const Io = std.Io;
const clock_mod = @import("clock.zig");
const net = @import("net.zig");
const qq_mock = @import("qq_mock.zig");
const deepseek_mock = @import("deepseek_mock.zig");
const fixture = @import("fixture.zig");
const history = @import("history.zig");

pub const Harness = struct {
    allocator: std.mem.Allocator,
    io: Io,
    clock: clock_mod.Clock = .{},
    qq: qq_mock.Mock,
    deepseek: deepseek_mock.Mock,

    pub fn start(allocator: std.mem.Allocator, io: Io) !Harness {
        var harness: Harness = .{
            .allocator = allocator,
            .io = io,
            .qq = try qq_mock.Mock.start(allocator, io),
            .deepseek = try deepseek_mock.Mock.start(allocator, io),
        };
        errdefer harness.qq.deinit();
        errdefer harness.deepseek.deinit();
        return harness;
    }

    pub fn serve(self: *Harness) !void {
        try self.qq.spawn();
        try self.deepseek.spawn();
    }

    pub fn deinit(self: *Harness) void {
        self.qq.deinit();
        self.deepseek.deinit();
        self.* = undefined;
    }

    pub fn qqBase(self: *Harness) ![]u8 {
        return self.qq.httpBase(self.allocator);
    }

    pub fn modelBase(self: *Harness) ![]u8 {
        return self.deepseek.baseUrl(self.allocator);
    }
};

fn waitFlag(io: Io, flag: *std.atomic.Value(bool)) !void {
    var spins: usize = 0;
    while (!flag.load(.seq_cst)) {
        if (spins > 400) return error.Timeout;
        try Io.sleep(io, .fromMilliseconds(10), .awake);
        spins += 1;
    }
}

fn waitReplies(io: Io, mock: *qq_mock.Mock, count: usize) !void {
    var spins: usize = 0;
    while (mock.replyCount() < count) {
        if (spins > 400) return error.Timeout;
        try Io.sleep(io, .fromMilliseconds(10), .awake);
        spins += 1;
    }
}

fn startActor(allocator: std.mem.Allocator, harness: *Harness, channel: fixture.Channel, conversation: []const u8, host: []const u8) !fixture.Actor {
    return fixture.Actor.init(allocator, &harness.clock, channel, conversation, host);
}

fn modelFor(harness: *Harness, base: []const u8) fixture.Model {
    return .{
        .allocator = harness.allocator,
        .io = harness.io,
        .base_url = base,
    };
}

fn inbound(channel: fixture.Channel, conversation: []const u8, author: []const u8, msg_id: []const u8, content: []const u8, seq: i64) fixture.Inbound {
    return .{
        .event_id = msg_id,
        .msg_id = msg_id,
        .msg_idx = msg_id,
        .dispatch_s = seq,
        .channel = channel,
        .conversation_id = conversation,
        .author_id = author,
        .content = content,
    };
}

test "full C2C loop uses mock QQ and mock DeepSeek only" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var harness = try Harness.start(allocator, io);
    defer harness.deinit();
    try harness.serve();

    const qq_base = try harness.qqBase();
    defer allocator.free(qq_base);
    const model_base = try harness.modelBase();
    defer allocator.free(model_base);
    try net.requireLoopbackUrl(qq_base);
    try net.requireLoopbackUrl(model_base);

    var actor = try startActor(allocator, &harness, .c2c, "user-c2c", "user-c2c");
    defer actor.deinit();
    const model = modelFor(&harness, model_base);
    var bot: fixture.Bot = .{
        .allocator = allocator,
        .io = io,
        .qq_base = qq_base,
        .model = model,
        .actor = &actor,
    };
    const thread = try std.Thread.spawn(.{}, fixture.Bot.run, .{&bot});
    defer {
        bot.stop.store(true, .seq_cst);
        harness.qq.dropWebsocket();
        thread.join();
    }

    try waitFlag(io, &bot.ready);
    try harness.qq.injectC2c("msg-start", "user-c2c", "/start");
    try waitReplies(io, &harness.qq, 1);
    try harness.qq.injectC2c("msg-create", "user-c2c", "/create Mira");
    try waitReplies(io, &harness.qq, 2);
    try harness.qq.injectC2c("msg-begin", "user-c2c", "/begin");
    try waitReplies(io, &harness.qq, 3);
    try harness.qq.injectC2c("msg-act", "user-c2c", "search the desk");
    try waitReplies(io, &harness.qq, 4);

    try std.testing.expect(harness.qq.seen_auth.load(.seq_cst));
    try std.testing.expect(harness.deepseek.saw_auth.load(.seq_cst));
    try std.testing.expect(harness.deepseek.calls.load(.seq_cst) >= 2);
    const reply = harness.qq.lastReplyContent() orelse return error.MissingReply;
    try std.testing.expect(reply.len > 0);
    const request = harness.deepseek.lastRequest() orelse return error.MissingRequest;
    try std.testing.expect(std.mem.indexOf(u8, request, "search the desk") != null or std.mem.indexOf(u8, request, "narrate-") != null);
}

test "SSE mock model path narrates a committed round" {
    const allocator = std.testing.allocator;
    var harness = try Harness.start(allocator, std.testing.io);
    defer harness.deinit();
    try harness.serve();
    const model_base = try harness.modelBase();
    defer allocator.free(model_base);
    try harness.deepseek.enqueue(.{ .sse = &.{ "You ", "find a key." } });
    try harness.deepseek.enqueue(.{ .sse = &.{"The lock turns."} });

    var actor = try startActor(allocator, &harness, .c2c, "user-sse", "user-sse");
    defer actor.deinit();
    var model = modelFor(&harness, model_base);
    model.stream = true;

    _ = try actor.handleInbound(inbound(.c2c, "user-sse", "user-sse", "s1", "/start", 1), &model);
    _ = try actor.handleInbound(inbound(.c2c, "user-sse", "user-sse", "s2", "/create Mira", 2), &model);
    _ = try actor.handleInbound(inbound(.c2c, "user-sse", "user-sse", "s3", "/begin", 3), &model);
    const result = try actor.handleInbound(inbound(.c2c, "user-sse", "user-sse", "s4", "open the door", 4), &model);
    try std.testing.expect(result.reply.len > 0);
}

test "duplicate msg_id is ignored before and after restart" {
    const allocator = std.testing.allocator;
    var harness = try Harness.start(allocator, std.testing.io);
    defer harness.deinit();
    try harness.serve();
    const model_base = try harness.modelBase();
    defer allocator.free(model_base);
    var actor = try startActor(allocator, &harness, .c2c, "user-dup", "user-dup");
    defer actor.deinit();
    var model = modelFor(&harness, model_base);

    const first = try actor.handleInbound(inbound(.c2c, "user-dup", "user-dup", "dup-1", "/start", 1), &model);
    try std.testing.expect(!first.duplicate);
    const second = try actor.handleInbound(inbound(.c2c, "user-dup", "user-dup", "dup-1", "/start", 2), &model);
    try std.testing.expect(second.duplicate);
    try actor.crashRestart();
    const rolls = actor.last_resolution_rolls;
    const third = try actor.handleInbound(inbound(.c2c, "user-dup", "user-dup", "dup-1", "/start", 3), &model);
    try std.testing.expect(third.duplicate);
    try std.testing.expectEqual(rolls, actor.last_resolution_rolls);
    try std.testing.expectEqual(fixture.Phase.creation, actor.phase);
}

test "resume replay of a committed dispatch does not apply twice" {
    const allocator = std.testing.allocator;
    var harness = try Harness.start(allocator, std.testing.io);
    defer harness.deinit();
    try harness.serve();
    const model_base = try harness.modelBase();
    defer allocator.free(model_base);
    var actor = try startActor(allocator, &harness, .c2c, "user-resume", "user-resume");
    defer actor.deinit();
    var model = modelFor(&harness, model_base);

    _ = try actor.handleInbound(inbound(.c2c, "user-resume", "user-resume", "r1", "/start", 7), &model);
    const hp = actor.hp;
    const replay = try actor.handleInbound(inbound(.c2c, "user-resume", "user-resume", "r1", "/start", 7), &model);
    try std.testing.expect(replay.duplicate);
    try std.testing.expectEqual(hp, actor.hp);
    try std.testing.expectEqual(@as(i64, 7), actor.committed_s);
}

test "crash after commit before send recovers and sends once" {
    const allocator = std.testing.allocator;
    var harness = try Harness.start(allocator, std.testing.io);
    defer harness.deinit();
    try harness.serve();
    const model_base = try harness.modelBase();
    defer allocator.free(model_base);
    var actor = try startActor(allocator, &harness, .c2c, "user-crash1", "user-crash1");
    defer actor.deinit();
    var model = modelFor(&harness, model_base);

    actor.crash = .after_commit_before_send;
    try std.testing.expectError(error.SimulatedCrash, actor.handleInbound(inbound(.c2c, "user-crash1", "user-crash1", "c1", "/start", 1), &model));
    try std.testing.expect(actor.outbox.items.len >= 1);
    try std.testing.expect(!actor.outbox.items[actor.outbox.items.len - 1].acked);
    try actor.recover();
    try std.testing.expect(actor.outbox.items[actor.outbox.items.len - 1].acked);
    try std.testing.expectEqual(@as(u32, 1), actor.outbox.items[actor.outbox.items.len - 1].msg_seq);
}

test "crash after send before ack retries the same msg_seq" {
    const allocator = std.testing.allocator;
    var harness = try Harness.start(allocator, std.testing.io);
    defer harness.deinit();
    try harness.serve();
    const model_base = try harness.modelBase();
    defer allocator.free(model_base);
    var actor = try startActor(allocator, &harness, .c2c, "user-crash2", "user-crash2");
    defer actor.deinit();
    var model = modelFor(&harness, model_base);

    actor.crash = .after_send_before_ack;
    try std.testing.expectError(error.SimulatedCrash, actor.handleInbound(inbound(.c2c, "user-crash2", "user-crash2", "c2", "/start", 1), &model));
    const seq = actor.outbox.items[actor.outbox.items.len - 1].msg_seq;
    try actor.recover();
    try std.testing.expectEqual(seq, actor.outbox.items[actor.outbox.items.len - 1].msg_seq);
    try std.testing.expect(actor.outbox.items[actor.outbox.items.len - 1].acked);
}

test "action wins when it commits before timeout" {
    const allocator = std.testing.allocator;
    var harness = try Harness.start(allocator, std.testing.io);
    defer harness.deinit();
    try harness.serve();
    const model_base = try harness.modelBase();
    defer allocator.free(model_base);
    var actor = try startActor(allocator, &harness, .c2c, "user-race1", "user-race1");
    defer actor.deinit();
    var model = modelFor(&harness, model_base);

    _ = try actor.handleInbound(inbound(.c2c, "user-race1", "user-race1", "a1", "/start", 1), &model);
    _ = try actor.handleInbound(inbound(.c2c, "user-race1", "user-race1", "a2", "/create Mira", 2), &model);
    _ = try actor.handleInbound(inbound(.c2c, "user-race1", "user-race1", "a3", "/begin", 3), &model);
    harness.clock.advance(1_000);
    const action = try actor.handleInbound(inbound(.c2c, "user-race1", "user-race1", "a4", "look around", 4), &model);
    try std.testing.expect(!action.rejected);
    harness.clock.advance(clock_mod.action_timeout_ms);
    const timeout = try actor.fireTimeout(&model);
    try std.testing.expect(timeout.rejected);
}

test "timeout wins when it commits before a late action" {
    const allocator = std.testing.allocator;
    var harness = try Harness.start(allocator, std.testing.io);
    defer harness.deinit();
    try harness.serve();
    const model_base = try harness.modelBase();
    defer allocator.free(model_base);
    var actor = try startActor(allocator, &harness, .c2c, "user-race2", "user-race2");
    defer actor.deinit();
    var model = modelFor(&harness, model_base);

    _ = try actor.handleInbound(inbound(.c2c, "user-race2", "user-race2", "b1", "/start", 1), &model);
    _ = try actor.handleInbound(inbound(.c2c, "user-race2", "user-race2", "b2", "/create Mira", 2), &model);
    _ = try actor.handleInbound(inbound(.c2c, "user-race2", "user-race2", "b3", "/begin", 3), &model);
    harness.clock.advance(clock_mod.action_timeout_ms);
    const timeout = try actor.fireTimeout(&model);
    try std.testing.expect(!timeout.rejected);
    const rolls = actor.last_resolution_rolls;
    const late = try actor.handleInbound(inbound(.c2c, "user-race2", "user-race2", "b4", "look around", 4), &model);
    try std.testing.expect(late.rejected);
    try std.testing.expectEqual(rolls, actor.last_resolution_rolls);
}

test "restart mid-round keeps committed dice and HP" {
    const allocator = std.testing.allocator;
    var harness = try Harness.start(allocator, std.testing.io);
    defer harness.deinit();
    try harness.serve();
    const model_base = try harness.modelBase();
    defer allocator.free(model_base);
    var actor = try startActor(allocator, &harness, .c2c, "user-mid", "user-mid");
    defer actor.deinit();
    var model = modelFor(&harness, model_base);

    _ = try actor.handleInbound(inbound(.c2c, "user-mid", "user-mid", "m1", "/start", 1), &model);
    _ = try actor.handleInbound(inbound(.c2c, "user-mid", "user-mid", "m2", "/create Mira", 2), &model);
    _ = try actor.handleInbound(inbound(.c2c, "user-mid", "user-mid", "m3", "/begin", 3), &model);
    _ = try actor.handleInbound(inbound(.c2c, "user-mid", "user-mid", "m4", "search", 4), &model);
    const hp = actor.hp;
    const roll = actor.last_roll;
    const rng = actor.rng;
    try actor.recover();
    try std.testing.expectEqual(hp, actor.hp);
    try std.testing.expectEqual(roll, actor.last_roll);
    try std.testing.expectEqual(rng, actor.rng);
}

test "crash after DeepSeek interpret commit finishes narration without reroll" {
    const allocator = std.testing.allocator;
    var harness = try Harness.start(allocator, std.testing.io);
    defer harness.deinit();
    try harness.serve();
    const model_base = try harness.modelBase();
    defer allocator.free(model_base);
    var actor = try startActor(allocator, &harness, .c2c, "user-model-crash", "user-model-crash");
    defer actor.deinit();
    var model = modelFor(&harness, model_base);

    _ = try actor.handleInbound(inbound(.c2c, "user-model-crash", "user-model-crash", "d1", "/start", 1), &model);
    _ = try actor.handleInbound(inbound(.c2c, "user-model-crash", "user-model-crash", "d2", "/create Mira", 2), &model);
    _ = try actor.handleInbound(inbound(.c2c, "user-model-crash", "user-model-crash", "d3", "/begin", 3), &model);
    actor.crash = .after_commit_before_narrate;
    try std.testing.expectError(error.SimulatedCrash, actor.handleInbound(inbound(.c2c, "user-model-crash", "user-model-crash", "d4", "search", 4), &model));
    const rolls = actor.last_resolution_rolls;
    const roll = actor.last_roll;
    const hp = actor.hp;
    try actor.recover();
    try std.testing.expectEqual(rolls, actor.last_resolution_rolls);
    try std.testing.expectEqual(roll, actor.last_roll);
    try std.testing.expectEqual(hp, actor.hp);
    try std.testing.expect(actor.narration.len > 0);
}

test "model failure after commit uses template narration" {
    const allocator = std.testing.allocator;
    var harness = try Harness.start(allocator, std.testing.io);
    defer harness.deinit();
    try harness.serve();
    const model_base = try harness.modelBase();
    defer allocator.free(model_base);
    try harness.deepseek.enqueue(.{ .json = "interpreted" });
    try harness.deepseek.enqueue(.{ .http_error = .internal_server_error });

    var actor = try startActor(allocator, &harness, .c2c, "user-fail", "user-fail");
    defer actor.deinit();
    var model = modelFor(&harness, model_base);

    _ = try actor.handleInbound(inbound(.c2c, "user-fail", "user-fail", "f1", "/start", 1), &model);
    _ = try actor.handleInbound(inbound(.c2c, "user-fail", "user-fail", "f2", "/create Mira", 2), &model);
    _ = try actor.handleInbound(inbound(.c2c, "user-fail", "user-fail", "f3", "/begin", 3), &model);
    const rolls_before = actor.last_resolution_rolls;
    const result = try actor.handleInbound(inbound(.c2c, "user-fail", "user-fail", "f4", "search", 4), &model);
    try std.testing.expect(std.mem.startsWith(u8, result.reply, "Template:"));
    try std.testing.expectEqual(rolls_before + 1, actor.last_resolution_rolls);
}

test "invalid model JSON falls back to template narration" {
    const allocator = std.testing.allocator;
    var harness = try Harness.start(allocator, std.testing.io);
    defer harness.deinit();
    try harness.serve();
    const model_base = try harness.modelBase();
    defer allocator.free(model_base);
    try harness.deepseek.enqueue(.{ .json = "interpreted" });
    try harness.deepseek.enqueue(.invalid_json);

    var actor = try startActor(allocator, &harness, .c2c, "user-json", "user-json");
    defer actor.deinit();
    var model = modelFor(&harness, model_base);

    _ = try actor.handleInbound(inbound(.c2c, "user-json", "user-json", "j1", "/start", 1), &model);
    _ = try actor.handleInbound(inbound(.c2c, "user-json", "user-json", "j2", "/create Mira", 2), &model);
    _ = try actor.handleInbound(inbound(.c2c, "user-json", "user-json", "j3", "/begin", 3), &model);
    const rolls_before = actor.last_resolution_rolls;
    const result = try actor.handleInbound(inbound(.c2c, "user-json", "user-json", "j4", "search", 4), &model);
    try std.testing.expect(std.mem.startsWith(u8, result.reply, "Template:"));
    try std.testing.expectEqual(rolls_before + 1, actor.last_resolution_rolls);
}

test "empty action is rejected at the collection boundary" {
    const allocator = std.testing.allocator;
    var harness = try Harness.start(allocator, std.testing.io);
    defer harness.deinit();
    try harness.serve();
    const model_base = try harness.modelBase();
    defer allocator.free(model_base);
    var actor = try startActor(allocator, &harness, .c2c, "user-empty", "user-empty");
    defer actor.deinit();
    var model = modelFor(&harness, model_base);
    _ = try actor.handleInbound(inbound(.c2c, "user-empty", "user-empty", "e1", "/start", 1), &model);
    _ = try actor.handleInbound(inbound(.c2c, "user-empty", "user-empty", "e2", "/create Mira", 2), &model);
    _ = try actor.handleInbound(inbound(.c2c, "user-empty", "user-empty", "e3", "/begin", 3), &model);
    const result = try actor.handleInbound(inbound(.c2c, "user-empty", "user-empty", "e4", "   ", 4), &model);
    try std.testing.expect(result.rejected);
    try std.testing.expectEqual(fixture.Phase.collecting, actor.phase);
}

test "both snapshots corrupt refuses recovery" {
    const allocator = std.testing.allocator;
    var harness = try Harness.start(allocator, std.testing.io);
    defer harness.deinit();
    try harness.serve();
    var actor = try startActor(allocator, &harness, .c2c, "user-corrupt", "user-corrupt");
    defer actor.deinit();
    try actor.corruptCurrentSnapshot();
    if (actor.snapshot_prev.len != 0) actor.snapshot_prev[0] ^= 0xff;
    try std.testing.expectError(error.CorruptSave, actor.recover());
}

test "corrupt snapshot falls back to previous snapshot" {
    const allocator = std.testing.allocator;
    var harness = try Harness.start(allocator, std.testing.io);
    defer harness.deinit();
    try harness.serve();
    const model_base = try harness.modelBase();
    defer allocator.free(model_base);
    var actor = try startActor(allocator, &harness, .c2c, "user-save", "user-save");
    defer actor.deinit();
    var model = modelFor(&harness, model_base);

    _ = try actor.handleInbound(inbound(.c2c, "user-save", "user-save", "p1", "/start", 1), &model);
    const hp = actor.hp;
    try actor.corruptCurrentSnapshot();
    actor.hp = 1;
    try actor.recover();
    try std.testing.expectEqual(hp, actor.hp);
}

test "truncated journal tail is discarded on recover" {
    const allocator = std.testing.allocator;
    var harness = try Harness.start(allocator, std.testing.io);
    defer harness.deinit();
    try harness.serve();
    var actor = try startActor(allocator, &harness, .c2c, "user-tail", "user-tail");
    defer actor.deinit();
    actor.truncateJournalTail();
    try actor.recover();
    try std.testing.expect(!actor.journal_tail_truncated);
}

test "C2C and group keys stay isolated for the same human" {
    const allocator = std.testing.allocator;
    var harness = try Harness.start(allocator, std.testing.io);
    defer harness.deinit();
    try harness.serve();
    const model_base = try harness.modelBase();
    defer allocator.free(model_base);
    var c2c = try startActor(allocator, &harness, .c2c, "human-1", "human-1");
    defer c2c.deinit();
    var group = try startActor(allocator, &harness, .group, "group-9", "member-1");
    defer group.deinit();
    var model = modelFor(&harness, model_base);

    _ = try c2c.handleInbound(inbound(.c2c, "human-1", "human-1", "iso-c", "/start", 1), &model);
    try std.testing.expectEqual(fixture.Phase.creation, c2c.phase);
    try std.testing.expectEqual(fixture.Phase.lobby, group.phase);

    var key_buf: [64]u8 = undefined;
    try std.testing.expect(!std.mem.eql(u8, c2c.actorKey(&key_buf), "group:group-9"));
}

test "gateway reconnect resumes without a live QQ host" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var harness = try Harness.start(allocator, io);
    defer harness.deinit();
    try harness.serve();
    const qq_base = try harness.qqBase();
    defer allocator.free(qq_base);
    const model_base = try harness.modelBase();
    defer allocator.free(model_base);

    var actor = try startActor(allocator, &harness, .c2c, "user-re", "user-re");
    defer actor.deinit();
    var bot: fixture.Bot = .{
        .allocator = allocator,
        .io = io,
        .qq_base = qq_base,
        .model = modelFor(&harness, model_base),
        .actor = &actor,
    };
    const thread = try std.Thread.spawn(.{}, fixture.Bot.run, .{&bot});
    defer {
        bot.stop.store(true, .seq_cst);
        harness.qq.dropWebsocket();
        thread.join();
    }

    try waitFlag(io, &bot.ready);
    harness.qq.dropWebsocket();
    bot.ready.store(false, .seq_cst);
    try waitFlag(io, &bot.ready);
    try std.testing.expect(harness.qq.resumed.load(.seq_cst) or harness.qq.identified.load(.seq_cst));
}

test "player departure and host transfer stay on one actor" {
    const allocator = std.testing.allocator;
    var harness = try Harness.start(allocator, std.testing.io);
    defer harness.deinit();
    try harness.serve();
    const model_base = try harness.modelBase();
    defer allocator.free(model_base);
    var actor = try startActor(allocator, &harness, .group, "group-host", "member-a");
    defer actor.deinit();
    var model = modelFor(&harness, model_base);

    _ = try actor.handleInbound(inbound(.group, "group-host", "member-a", "h1", "/host member-b", 1), &model);
    try std.testing.expectEqualStrings("member-b", actor.host_id);
    _ = try actor.handleInbound(inbound(.group, "group-host", "member-b", "h2", "/leave", 2), &model);
    try std.testing.expectEqual(fixture.Phase.ending, actor.phase);
}

test "oversize action is rejected" {
    const allocator = std.testing.allocator;
    var harness = try Harness.start(allocator, std.testing.io);
    defer harness.deinit();
    try harness.serve();
    const model_base = try harness.modelBase();
    defer allocator.free(model_base);
    var actor = try startActor(allocator, &harness, .c2c, "user-long", "user-long");
    defer actor.deinit();
    var model = modelFor(&harness, model_base);
    _ = try actor.handleInbound(inbound(.c2c, "user-long", "user-long", "l1", "/start", 1), &model);
    _ = try actor.handleInbound(inbound(.c2c, "user-long", "user-long", "l2", "/create Mira", 2), &model);
    _ = try actor.handleInbound(inbound(.c2c, "user-long", "user-long", "l3", "/begin", 3), &model);
    const long = "xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx";
    try std.testing.expect(long.len > fixture.action_limit);
    const result = try actor.handleInbound(inbound(.c2c, "user-long", "user-long", "l4", long, 4), &model);
    try std.testing.expect(result.rejected);
}

test "duplicate msg_idx is ignored even when msg_id differs" {
    const allocator = std.testing.allocator;
    var harness = try Harness.start(allocator, std.testing.io);
    defer harness.deinit();
    try harness.serve();
    const model_base = try harness.modelBase();
    defer allocator.free(model_base);
    var actor = try startActor(allocator, &harness, .c2c, "user-idx", "user-idx");
    defer actor.deinit();
    var model = modelFor(&harness, model_base);

    var first = inbound(.c2c, "user-idx", "user-idx", "idx-a", "/start", 1);
    first.msg_idx = "IDX-SHARED";
    _ = try actor.handleInbound(first, &model);
    var second = inbound(.c2c, "user-idx", "user-idx", "idx-b", "/start", 2);
    second.event_id = "evt-other";
    second.msg_idx = "IDX-SHARED";
    const dup = try actor.handleInbound(second, &model);
    try std.testing.expect(dup.duplicate);
}

test "webhook and gateway events share one actor path" {
    const allocator = std.testing.allocator;
    var harness = try Harness.start(allocator, std.testing.io);
    defer harness.deinit();
    try harness.serve();
    const model_base = try harness.modelBase();
    defer allocator.free(model_base);
    var actor = try startActor(allocator, &harness, .c2c, "user-hook", "user-hook");
    defer actor.deinit();
    var model = modelFor(&harness, model_base);

    var gateway = inbound(.c2c, "user-hook", "user-hook", "same-msg", "/start", 1);
    gateway.transport = .gateway;
    _ = try actor.handleInbound(gateway, &model);
    var hook = inbound(.c2c, "user-hook", "user-hook", "same-msg", "/start", 1);
    hook.transport = .webhook;
    const replay = try actor.handleInbound(hook, &model);
    try std.testing.expect(replay.duplicate);
    try std.testing.expectEqual(fixture.Phase.creation, actor.phase);
}

test "C2C and group isolation holds for similar looking ids" {
    const allocator = std.testing.allocator;
    var harness = try Harness.start(allocator, std.testing.io);
    defer harness.deinit();
    try harness.serve();
    const model_base = try harness.modelBase();
    defer allocator.free(model_base);
    var c2c = try startActor(allocator, &harness, .c2c, "SAMEID", "SAMEID");
    defer c2c.deinit();
    var group = try startActor(allocator, &harness, .group, "SAMEID", "MEMBER");
    defer group.deinit();
    var model = modelFor(&harness, model_base);

    _ = try c2c.handleInbound(inbound(.c2c, "SAMEID", "SAMEID", "iso-1", "/start", 1), &model);
    try std.testing.expectEqual(fixture.Phase.creation, c2c.phase);
    try std.testing.expectEqual(fixture.Phase.lobby, group.phase);
    var c2c_key: [32]u8 = undefined;
    var group_key: [32]u8 = undefined;
    try std.testing.expect(!std.mem.eql(u8, c2c.actorKey(&c2c_key), group.actorKey(&group_key)));
    try std.testing.expect(std.mem.indexOf(u8, c2c.actorKey(&c2c_key), "session") == null);
}

test "replay applies recorded events with zero io and zero rerolls" {
    const allocator = std.testing.allocator;
    var harness = try Harness.start(allocator, std.testing.io);
    defer harness.deinit();
    try harness.serve();
    var actor = try startActor(allocator, &harness, .c2c, "user-replay", "user-replay");
    defer actor.deinit();
    try actor.replayRecorded(17, 8, "recorded narration");
    try std.testing.expectEqual(@as(u8, 17), actor.last_roll);
    try std.testing.expectEqual(@as(i32, 8), actor.hp);
    try std.testing.expectEqual(@as(u32, 0), actor.replay_io_calls);
    try std.testing.expectEqual(@as(u32, 0), actor.replay_rerolls);
    try std.testing.expectEqualStrings("recorded narration", actor.narration);
}

test "intent recovery retries send with the stored msg_seq" {
    const allocator = std.testing.allocator;
    var harness = try Harness.start(allocator, std.testing.io);
    defer harness.deinit();
    try harness.serve();
    const model_base = try harness.modelBase();
    defer allocator.free(model_base);
    var actor = try startActor(allocator, &harness, .c2c, "user-intent", "user-intent");
    defer actor.deinit();
    var model = modelFor(&harness, model_base);

    actor.crash = .after_commit_before_send;
    try std.testing.expectError(error.SimulatedCrash, actor.handleInbound(inbound(.c2c, "user-intent", "user-intent", "intent-1", "/start", 1), &model));
    const seq = actor.outbox.items[actor.outbox.items.len - 1].msg_seq;
    try actor.recover();
    try std.testing.expectEqual(seq, actor.outbox.items[actor.outbox.items.len - 1].msg_seq);
    try std.testing.expect(actor.outbox.items[actor.outbox.items.len - 1].acked);
}

test "stale timer firing is ignored after rearm" {
    const allocator = std.testing.allocator;
    var harness = try Harness.start(allocator, std.testing.io);
    defer harness.deinit();
    try harness.serve();
    const model_base = try harness.modelBase();
    defer allocator.free(model_base);
    var actor = try startActor(allocator, &harness, .c2c, "user-timer", "user-timer");
    defer actor.deinit();
    var model = modelFor(&harness, model_base);

    _ = try actor.handleInbound(inbound(.c2c, "user-timer", "user-timer", "t1", "/start", 1), &model);
    _ = try actor.handleInbound(inbound(.c2c, "user-timer", "user-timer", "t2", "/create Mira", 2), &model);
    _ = try actor.handleInbound(inbound(.c2c, "user-timer", "user-timer", "t3", "/begin", 3), &model);
    const stale = actor.timer_generation - 1;
    harness.clock.advance(clock_mod.action_timeout_ms);
    const ignored = try actor.fireTimer(stale, &model);
    try std.testing.expect(ignored.rejected);
    try std.testing.expectEqual(fixture.Phase.collecting, actor.phase);
}

test "leave and host transfer during action collection stay on one mailbox" {
    const allocator = std.testing.allocator;
    var harness = try Harness.start(allocator, std.testing.io);
    defer harness.deinit();
    try harness.serve();
    const model_base = try harness.modelBase();
    defer allocator.free(model_base);
    var actor = try startActor(allocator, &harness, .group, "group-collect", "host-a");
    defer actor.deinit();
    var model = modelFor(&harness, model_base);

    _ = try actor.handleInbound(inbound(.group, "group-collect", "host-a", "c1", "/start", 1), &model);
    _ = try actor.handleInbound(inbound(.group, "group-collect", "host-a", "c2", "/create Mira", 2), &model);
    _ = try actor.handleInbound(inbound(.group, "group-collect", "host-a", "c3", "/begin", 3), &model);
    try std.testing.expectEqual(fixture.Phase.collecting, actor.phase);
    _ = try actor.handleInbound(inbound(.group, "group-collect", "host-a", "c4", "/host host-b", 4), &model);
    try std.testing.expectEqualStrings("host-b", actor.host_id);
    _ = try actor.handleInbound(inbound(.group, "group-collect", "host-b", "c5", "/leave", 5), &model);
    try std.testing.expectEqual(fixture.Phase.ending, actor.phase);
}

test "crash restart replays journal without reroll or model io" {
    const allocator = std.testing.allocator;
    var harness = try Harness.start(allocator, std.testing.io);
    defer harness.deinit();
    try harness.serve();
    const model_base = try harness.modelBase();
    defer allocator.free(model_base);
    var actor = try startActor(allocator, &harness, .c2c, "user-journal", "user-journal");
    defer actor.deinit();
    var model = modelFor(&harness, model_base);

    _ = try actor.handleInbound(inbound(.c2c, "user-journal", "user-journal", "jr1", "/start", 1), &model);
    _ = try actor.handleInbound(inbound(.c2c, "user-journal", "user-journal", "jr2", "/create Mira", 2), &model);
    _ = try actor.handleInbound(inbound(.c2c, "user-journal", "user-journal", "jr3", "/begin", 3), &model);
    _ = try actor.handleInbound(inbound(.c2c, "user-journal", "user-journal", "jr4", "search", 4), &model);
    const hp = actor.hp;
    const roll = actor.last_roll;
    const rng = actor.rng;
    const rolls = actor.last_resolution_rolls;
    const calls = harness.deepseek.calls.load(.seq_cst);
    const narration = try allocator.dupe(u8, actor.narration);
    defer allocator.free(narration);

    try actor.crashRestart();
    try std.testing.expectEqual(hp, actor.hp);
    try std.testing.expectEqual(roll, actor.last_roll);
    try std.testing.expectEqual(rng, actor.rng);
    try std.testing.expectEqual(rolls, actor.last_resolution_rolls);
    try std.testing.expectEqual(calls, harness.deepseek.calls.load(.seq_cst));
    try std.testing.expectEqual(@as(u32, 0), actor.replay_io_calls);
    try std.testing.expectEqual(@as(u32, 0), actor.replay_rerolls);
    try std.testing.expectEqualStrings(narration, actor.narration);
}

test "tree replay after crash restores the recorded public view" {
    const allocator = std.testing.allocator;
    var harness = try Harness.start(allocator, std.testing.io);
    defer harness.deinit();
    try harness.serve();
    const model_base = try harness.modelBase();
    defer allocator.free(model_base);
    var actor = try startActor(allocator, &harness, .c2c, "user-tree", "user-tree");
    defer actor.deinit();
    var model = modelFor(&harness, model_base);

    _ = try actor.handleInbound(inbound(.c2c, "user-tree", "user-tree", "tr1", "/start", 1), &model);
    _ = try actor.handleInbound(inbound(.c2c, "user-tree", "user-tree", "tr2", "/create Mira", 2), &model);
    const before = try actor.tree.view(.{ .kind = .public }, allocator);
    defer history.freeView(allocator, before);
    const calls = harness.deepseek.calls.load(.seq_cst);

    try actor.crashRestart();
    const after = try actor.tree.view(.{ .kind = .public }, allocator);
    defer history.freeView(allocator, after);
    try std.testing.expectEqual(before.len, after.len);
    try std.testing.expectEqualStrings(before[before.len - 1], after[after.len - 1]);
    try std.testing.expectEqual(calls, harness.deepseek.calls.load(.seq_cst));
}

test "crash after commit then restart retries the stored msg_seq" {
    const allocator = std.testing.allocator;
    var harness = try Harness.start(allocator, std.testing.io);
    defer harness.deinit();
    try harness.serve();
    const model_base = try harness.modelBase();
    defer allocator.free(model_base);
    var actor = try startActor(allocator, &harness, .c2c, "user-reseq", "user-reseq");
    defer actor.deinit();
    var model = modelFor(&harness, model_base);

    actor.crash = .after_commit_before_send;
    try std.testing.expectError(error.SimulatedCrash, actor.handleInbound(inbound(.c2c, "user-reseq", "user-reseq", "rs1", "/start", 1), &model));
    const seq = actor.outbox.items[actor.outbox.items.len - 1].msg_seq;
    try actor.crashRestart();
    try std.testing.expectEqual(seq, actor.outbox.items[actor.outbox.items.len - 1].msg_seq);
    try std.testing.expect(actor.outbox.items[actor.outbox.items.len - 1].acked);
    try std.testing.expectEqual(fixture.Phase.creation, actor.phase);
}
