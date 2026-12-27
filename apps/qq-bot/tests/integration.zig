//! Integration tests with local mock fixtures. Live QQ and DeepSeek calls are
//! not exercised here.

const std = @import("std");
const qq_bot = @import("qq_bot");
const qq_api = @import("qq_api");

test "C2C help fixture routes through qq-api event parsing" {
    if (comptime !qq_bot.live.api_ready) return error.SkipZigTest;
    try expectFixtureReply("c2c-help.json");
}

test "group at help fixture routes through qq-api event parsing" {
    if (comptime !qq_bot.live.api_ready) return error.SkipZigTest;
    try expectFixtureReply("group-at-help.json");
}

test "qq-api C2C fixture uses the mock model" {
    if (comptime !qq_bot.live.api_ready) return error.SkipZigTest;
    var parsed = try qq_api.parseEvent(std.testing.allocator, qq_api.fixtures.c2c_message_create);
    defer parsed.deinit();
    const message = qq_bot.live.inboundFromEvent(&parsed).?;
    try std.testing.expect(message.kind == .c2c);
    try std.testing.expectEqualStrings("USEROPENID", parsed.conversation().?.id);

    var harness: Harness = undefined;
    try harness.init();
    defer harness.deinit();
    const reply = try qq_bot.router.handle(&harness.ctx, message);
    defer harness.allocator.free(reply);
    try std.testing.expectEqualStrings("pong", reply);
}

test "qq-api group fixture stays on the group conversation key" {
    if (comptime !qq_bot.live.api_ready) return error.SkipZigTest;
    var parsed = try qq_api.parseEvent(std.testing.allocator, qq_api.fixtures.group_at_message_create);
    defer parsed.deinit();
    const message = qq_bot.live.inboundFromEvent(&parsed).?;
    try std.testing.expect(message.kind == .group);
    const key = try qq_bot.session.SessionStore.conversationKey(std.testing.allocator, message);
    defer std.testing.allocator.free(key);
    try std.testing.expectEqualStrings("group:GROUPOPENID", key);
    try std.testing.expect(!std.mem.eql(u8, message.group_openid, message.member_openid));
}

test "duplicate inbound after restart does not re-call the model" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_path = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer std.testing.allocator.free(dir_path);
    var first = try qq_bot.app.App.initOffline(std.testing.allocator, io, .{
        .data_dir = dir_path,
        .outbox_min_interval_ms = 0,
    });
    const message = qq_bot.ports.InboundMessage{
        .kind = .c2c,
        .message_id = "m-int-dup",
        .content = "hello",
        .user_openid = "u-int",
        .event_id = "e-int-dup",
        .msg_idx = "idx-int",
        .inbound_msg_seq = 2,
    };
    try first.handleAndReply(message);
    try std.testing.expectEqual(@as(u32, 1), first.mock_model.calls);
    first.deinit();

    var second = try qq_bot.app.App.initOffline(std.testing.allocator, io, .{
        .data_dir = dir_path,
        .outbox_min_interval_ms = 0,
    });
    defer second.deinit();
    try second.handleAndReply(message);
    try std.testing.expectEqual(@as(u32, 0), second.mock_model.calls);
    try std.testing.expectEqual(@as(usize, 0), second.mock_qq.sends.items.len);
}

test "crash before send recovers with the same msg_seq" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_path = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer std.testing.allocator.free(dir_path);
    var first = try qq_bot.app.App.initOffline(std.testing.allocator, io, .{
        .data_dir = dir_path,
        .outbox_min_interval_ms = 0,
    });
    first.crash_point = .after_commit_before_send;
    try std.testing.expectError(error.SimulatedCrash, first.handleAndReply(.{
        .kind = .c2c,
        .message_id = "m-int-seq",
        .content = "/help",
        .user_openid = "u-int",
        .event_id = "e-int-seq",
    }));
    first.deinit();

    var second = try qq_bot.app.App.initOffline(std.testing.allocator, io, .{
        .data_dir = dir_path,
        .outbox_min_interval_ms = 0,
    });
    defer second.deinit();
    try std.testing.expect(second.mock_qq.sends.items.len >= 1);
    try std.testing.expectEqual(@as(i32, 1), second.mock_qq.sends.items[0].msg_seq);
}

test "C2C and group keys stay isolated for the same looking id" {
    const c2c = try qq_bot.session.SessionStore.conversationKey(std.testing.allocator, .{
        .kind = .c2c,
        .message_id = "m",
        .content = "x",
        .user_openid = "same",
    });
    defer std.testing.allocator.free(c2c);
    const group = try qq_bot.session.SessionStore.conversationKey(std.testing.allocator, .{
        .kind = .group,
        .message_id = "m",
        .content = "x",
        .group_openid = "same",
        .member_openid = "mem",
    });
    defer std.testing.allocator.free(group);
    try std.testing.expect(!std.mem.eql(u8, c2c, group));
}

test "group TRPG fixture starts a lobby" {
    if (comptime !qq_bot.live.api_ready) return error.SkipZigTest;
    const raw = try readFixture(std.testing.allocator, "group-at-trpg.json");
    defer std.testing.allocator.free(raw);
    var parsed = try qq_api.parseEvent(std.testing.allocator, raw);
    defer parsed.deinit();
    const message = qq_bot.live.inboundFromEvent(&parsed).?;
    try std.testing.expect(message.kind == .group);

    var harness: Harness = undefined;
    try harness.init();
    defer harness.deinit();
    const reply = try qq_bot.router.handle(&harness.ctx, message);
    defer harness.allocator.free(reply);
    try std.testing.expect(std.mem.indexOf(u8, reply, "lobby") != null);
}

test "webhook validation fixture is accepted by qq-api" {
    if (comptime !qq_bot.live.api_ready) return error.SkipZigTest;
    const secret = "DG5g3B4j9X2KOErG";
    const ts = "1725442341";
    var hex: [qq_api.sign.signature_hex_length]u8 = undefined;
    try qq_api.sign.signHex(std.testing.allocator, secret, ts, qq_api.fixtures.webhook_validation, &hex);
    var response = try qq_api.webhook.handle(std.testing.allocator, std.testing.io, .{
        .secret = secret,
        .max_skew_seconds = 0,
    }, .{
        .signature_hex = &hex,
        .timestamp = ts,
        .body = qq_api.fixtures.webhook_validation,
    });
    defer response.deinit(std.testing.allocator);
    try std.testing.expectEqual(std.http.Status.ok, response.status);
    try std.testing.expect(std.mem.indexOf(u8, response.body, "plain_token") != null);
}

fn expectFixtureReply(name: []const u8) !void {
    if (comptime !qq_bot.live.api_ready) return error.SkipZigTest;
    const raw = try readFixture(std.testing.allocator, name);
    defer std.testing.allocator.free(raw);
    var parsed = try qq_api.parseEvent(std.testing.allocator, raw);
    defer parsed.deinit();
    const message = qq_bot.live.inboundFromEvent(&parsed).?;
    var harness: Harness = undefined;
    try harness.init();
    defer harness.deinit();
    const reply = try qq_bot.router.handle(&harness.ctx, message);
    defer harness.allocator.free(reply);
    try std.testing.expect(reply.len > 0);
}

fn readFixture(allocator: std.mem.Allocator, name: []const u8) ![]u8 {
    const candidates = [_][]const u8{
        "apps/qq-bot/tests/fixtures",
        "tests/fixtures",
        "../tests/fixtures",
    };
    const io = std.testing.io;
    for (candidates) |dir| {
        const path = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ dir, name });
        defer allocator.free(path);
        const bytes = std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(64 * 1024)) catch continue;
        return bytes;
    }
    return error.FixtureNotFound;
}

const Harness = struct {
    allocator: std.mem.Allocator,
    sessions: qq_bot.session.SessionStore,
    games: qq_bot.aggregate.Store,
    clock: qq_bot.clock.ManualClock = .{},
    timers: qq_bot.timers.Scheduler,
    pending: std.StringHashMap(qq_bot.router.PendingNav),
    content_mock: qq_bot.router.MockContent = .{},
    model_mock: qq_bot.router.MockModel = .{},
    trpg_mock: qq_bot.trpg_mock.Mock = .{},
    deliberation: @import("qq_bot").deliberation.Store,
    model_calls: u32 = 0,
    ctx: qq_bot.router.Context = undefined,

    fn init(self: *Harness) !void {
        self.* = .{
            .allocator = std.testing.allocator,
            .sessions = qq_bot.session.SessionStore.init(std.testing.allocator, 8),
            .games = qq_bot.aggregate.Store.init(std.testing.allocator, 1, 60_000, 80),
            .timers = qq_bot.timers.Scheduler.init(std.testing.allocator),
            .pending = std.StringHashMap(qq_bot.router.PendingNav).init(std.testing.allocator),
            .deliberation = qq_bot.deliberation.Store.init(std.testing.allocator),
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
            .deliberation = &self.deliberation,
            .model_calls = &self.model_calls,
        };
    }

    fn deinit(self: *Harness) void {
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
    }
};
