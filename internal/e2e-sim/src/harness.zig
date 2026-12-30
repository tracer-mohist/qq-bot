//! Offline harness that starts loopback mocks and drives the real qq-bot app.

const std = @import("std");
const Io = std.Io;
const net = @import("net.zig");
const qq_mock = @import("qq_mock.zig");
const deepseek_mock = @import("deepseek_mock.zig");
const qq_bot = @import("qq_bot");
const qq_api = @import("qq_api");

pub const Harness = struct {
    allocator: std.mem.Allocator,
    io: Io,
    qq: qq_mock.Mock,
    deepseek: deepseek_mock.Mock,
    qq_base: []u8 = &.{},
    model_base: []u8 = &.{},

    pub fn start(allocator: std.mem.Allocator, io: Io) !Harness {
        var harness: Harness = .{
            .allocator = allocator,
            .io = io,
            .qq = try qq_mock.Mock.start(allocator, io),
            .deepseek = try deepseek_mock.Mock.start(allocator, io),
        };
        errdefer harness.qq.deinit();
        errdefer harness.deepseek.deinit();
        harness.qq_base = try harness.qq.httpBase(allocator);
        errdefer allocator.free(harness.qq_base);
        harness.model_base = try harness.deepseek.baseUrl(allocator);
        errdefer allocator.free(harness.model_base);
        try net.requireLoopbackUrl(harness.qq_base);
        try net.requireLoopbackUrl(harness.model_base);
        return harness;
    }

    pub fn serve(self: *Harness) !void {
        try self.qq.spawn();
        try self.deepseek.spawn();
    }

    pub fn deinit(self: *Harness) void {
        self.qq.deinit();
        self.deepseek.deinit();
        if (self.qq_base.len > 0) self.allocator.free(self.qq_base);
        if (self.model_base.len > 0) self.allocator.free(self.model_base);
        self.* = undefined;
    }

    pub fn qqBase(self: *Harness) []const u8 {
        return self.qq_base;
    }

    pub fn modelBase(self: *Harness) []const u8 {
        return self.model_base;
    }
};

fn dummyEnviron() std.process.Environ {
    const Holder = struct {
        var entries: [1:null]?[*:0]const u8 = .{undefined};
        const line: [:0]const u8 = "DEEPSEEK_API_KEY=e2e-model-token";
    };
    Holder.entries[0] = Holder.line.ptr;
    return .{ .block = .{ .slice = &Holder.entries } };
}

const LiveApp = struct {
    app: qq_bot.app.App,

    fn init(harness: *Harness, data_dir: []const u8) !LiveApp {
        return .{
            .app = try qq_bot.app.App.init(harness.allocator, harness.io, dummyEnviron(), .{
                .qq_api_base = harness.qqBase(),
                .deepseek_base_url = harness.modelBase(),
                .data_dir = data_dir,
                .outbox_min_interval_ms = 0,
                .reconnect_backoff_ms = 20,
                .gateway_fetch_min_interval_ms = 0,
            }, .{
                .app_id = qq_mock.dummy_app_id,
                .app_secret = qq_mock.dummy_credential,
                .deepseek_api_key = deepseek_mock.dummy_token,
            }),
        };
    }

    fn deinit(self: *LiveApp) void {
        self.app.deinit() catch |err| {
            std.debug.panic("App.deinit failed: {s}", .{@errorName(err)});
        };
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

fn waitCalls(io: Io, mock: *deepseek_mock.Mock, count: u32) !void {
    var spins: usize = 0;
    while (mock.calls.load(.seq_cst) < count) {
        if (spins > 400) return error.Timeout;
        try Io.sleep(io, .fromMilliseconds(10), .awake);
        spins += 1;
    }
}

fn dataDir(tmp: *std.testing.TmpDir, buf: []u8) ![]const u8 {
    return std.fmt.bufPrint(buf, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
}

fn c2c(msg_id: []const u8, user: []const u8, content: []const u8) qq_bot.ports.InboundMessage {
    return .{
        .kind = .c2c,
        .message_id = msg_id,
        .content = content,
        .user_openid = user,
        .event_id = msg_id,
        .msg_idx = msg_id,
    };
}

fn removeSnapshots(io: Io, dir_path: []const u8) !void {
    var cwd = Io.Dir.cwd();
    var dir = try cwd.openDir(io, dir_path, .{});
    defer dir.close(io);
    dir.deleteFile(io, "snapshot.json") catch |err| switch (err) {
        error.FileNotFound => {},
        else => |e| return e,
    };
    dir.deleteFile(io, "snapshot.prev") catch |err| switch (err) {
        error.FileNotFound => {},
        else => |e| return e,
    };
}

const Runner = struct {
    app: *qq_bot.app.App,
    err: ?anyerror = null,
    done: std.atomic.Value(bool) = .init(false),

    fn run(self: *Runner) void {
        self.app.run() catch |err| {
            self.err = err;
        };
        self.done.store(true, .release);
    }
};

fn stopRunner(harness: *Harness, app: *qq_bot.app.App, thread: std.Thread) void {
    app.requestStop() catch |err| harness.qq.recordError(err);
    harness.qq.dropWebsocket() catch |err| harness.qq.recordError(err);
    harness.qq.wakeGateway() catch |err| harness.qq.recordError(err);
    thread.join();
}

test "loopback bases stay on 127.0.0.1" {
    var harness = try Harness.start(std.testing.allocator, std.testing.io);
    defer harness.deinit();
    try std.testing.expect(net.isLoopbackUrl(harness.qqBase()));
    try std.testing.expect(net.isLoopbackUrl(harness.modelBase()));
}

test "C2C chat through gateway router DeepSeek mock and QQ reply" {
    var threaded: std.Io.Threaded = .init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var harness = try Harness.start(std.testing.allocator, io);
    defer harness.deinit();
    try harness.serve();
    try harness.deepseek.enqueue(.{ .json = "pong-from-mock" });

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buf: [128]u8 = undefined;
    const dir_path = try dataDir(&tmp, &dir_buf);

    var live = try LiveApp.init(&harness, dir_path);
    defer live.deinit();
    var runner = Runner{ .app = &live.app };
    const thread = try std.Thread.spawn(.{}, Runner.run, .{&runner});
    defer stopRunner(&harness, &live.app, thread);

    try waitFlag(io, &harness.qq.identified);
    try harness.qq.injectC2c("m-chat", "u-chat", "hello table");
    try waitReplies(io, &harness.qq, 1);
    try waitCalls(io, &harness.deepseek, 1);
    try std.testing.expectEqualStrings("pong-from-mock", harness.qq.lastReplyContent().?);
    try std.testing.expect(harness.deepseek.saw_auth.load(.seq_cst));
    try std.testing.expect(harness.qq.seen_auth.load(.seq_cst));
    try std.testing.expectEqual(@as(u32, 1), live.app.model_calls);
    if (runner.err) |err| return err;
}

test "C2C chat through live REST and DeepSeek mock" {
    const io = std.testing.io;
    var harness = try Harness.start(std.testing.allocator, io);
    defer harness.deinit();
    try harness.serve();
    try harness.deepseek.enqueue(.{ .json = "pong-from-mock" });

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buf: [128]u8 = undefined;
    const dir_path = try dataDir(&tmp, &dir_buf);

    var live = try LiveApp.init(&harness, dir_path);
    defer live.deinit();
    try live.app.handleAndReply(c2c("m-rest", "u-rest", "hello table"));
    try std.testing.expectEqualStrings("pong-from-mock", harness.qq.lastReplyContent().?);
    try std.testing.expectEqual(@as(u32, 1), harness.deepseek.calls.load(.seq_cst));
}

test "live REST duplicate send code acks the same pair" {
    const io = std.testing.io;
    var harness = try Harness.start(std.testing.allocator, io);
    defer harness.deinit();
    harness.qq.rejectNext(40054005, 1);
    try harness.serve();
    try harness.deepseek.enqueue(.{ .json = "pong-from-mock" });

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buf: [128]u8 = undefined;
    const dir_path = try dataDir(&tmp, &dir_buf);

    var live = try LiveApp.init(&harness, dir_path);
    defer live.deinit();
    try live.app.handleAndReply(c2c("m-dup-live", "u-dup-live", "hello table"));
    try std.testing.expectEqual(@as(usize, 0), harness.qq.replyCount());
    try std.testing.expectEqual(@as(u32, 1), harness.qq.sendAttemptCount());
    try std.testing.expectEqual(@as(i32, 1), harness.qq.lastAttemptSeq());
    try std.testing.expect(live.app.dedup.lookup(&.{"m-dup-live"}).?.acked);
    try std.testing.expectEqual(@as(usize, 0), live.app.outbox.items.items.len);
}

test "live REST permanent rejection is dropped without retry" {
    const io = std.testing.io;
    var harness = try Harness.start(std.testing.allocator, io);
    defer harness.deinit();
    harness.qq.rejectNext(40054004, 4);
    try harness.serve();
    try harness.deepseek.enqueue(.{ .json = "pong-from-mock" });

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buf: [128]u8 = undefined;
    const dir_path = try dataDir(&tmp, &dir_buf);

    var live = try LiveApp.init(&harness, dir_path);
    defer live.deinit();
    try live.app.handleAndReply(c2c("m-drop-live", "u-drop-live", "hello table"));
    try std.testing.expectEqual(@as(usize, 0), harness.qq.replyCount());
    try std.testing.expectEqual(@as(u32, 1), harness.qq.sendAttemptCount());
    try std.testing.expect(!live.app.dedup.lookup(&.{"m-drop-live"}).?.acked);
    try std.testing.expect(live.app.dedup.lookup(&.{"m-drop-live"}).?.dropped);
    try std.testing.expectEqual(@as(usize, 0), live.app.outbox.items.items.len);
    try live.app.handleAndReply(c2c("m-drop-live", "u-drop-live", "hello table"));
    try std.testing.expectEqual(@as(u32, 1), harness.qq.sendAttemptCount());
}

test "C2C TRPG narrative round uses the real app and DeepSeek mock" {
    const io = std.testing.io;
    var harness = try Harness.start(std.testing.allocator, io);
    defer harness.deinit();
    try harness.serve();
    try harness.deepseek.enqueue(.{ .json = "" });
    try harness.deepseek.enqueue(.{ .json = "" });
    try harness.deepseek.enqueue(.{ .json = "" });
    try harness.deepseek.enqueue(.{ .json = "" });

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buf: [128]u8 = undefined;
    const dir_path = try dataDir(&tmp, &dir_buf);

    var live = try LiveApp.init(&harness, dir_path);
    defer live.deinit();

    try live.app.handleAndReply(c2c("m-start", "u-trpg", "/trpg start"));
    try std.testing.expect(std.mem.indexOf(u8, harness.qq.lastReplyContent().?, "lobby") != null);
    try live.app.handleAndReply(c2c("m-join", "u-trpg", "/trpg join"));
    try live.app.handleAndReply(c2c("m-begin", "u-trpg", "/trpg begin"));
    try live.app.handleAndReply(c2c("m-act", "u-trpg", "I lift the lantern"));
    const reply = harness.qq.lastReplyContent().?;
    try std.testing.expect(reply.len > 0);
    try std.testing.expect(std.mem.indexOf(u8, reply, "gate") != null or std.mem.indexOf(u8, reply, "resolved") != null);
    try std.testing.expect(harness.deepseek.calls.load(.seq_cst) >= 1);
    const game = live.app.games.getByChannel("c2c:u-trpg", null) orelse return error.MissingGame;
    try std.testing.expect(game.recorded_narration.len > 0 or game.last_resolution.len > 0);
}

test "roll commits through trpg-core decide and apply" {
    const io = std.testing.io;
    var harness = try Harness.start(std.testing.allocator, io);
    defer harness.deinit();
    try harness.serve();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buf: [128]u8 = undefined;
    const dir_path = try dataDir(&tmp, &dir_buf);

    var live = try LiveApp.init(&harness, dir_path);
    defer live.deinit();
    try live.app.handleAndReply(c2c("m-roll", "u-roll", "/roll 1d20"));
    const reply = harness.qq.lastReplyContent().?;
    try std.testing.expect(std.mem.startsWith(u8, reply, "1d20="));
    try std.testing.expect(live.app.games.table_rules.last_roll != null);
    try std.testing.expectEqualStrings("1d20", live.app.games.table_rules.last_roll_expr);
    try std.testing.expectEqual(@as(u32, 0), harness.deepseek.calls.load(.seq_cst));
}

test "crash restart retries the stored msg_seq" {
    const io = std.testing.io;
    var harness = try Harness.start(std.testing.allocator, io);
    defer harness.deinit();
    try harness.serve();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buf: [128]u8 = undefined;
    const dir_path = try dataDir(&tmp, &dir_buf);

    var first = try LiveApp.init(&harness, dir_path);
    first.app.crash_point = .after_commit_before_send;
    try std.testing.expectError(error.SimulatedCrash, first.app.handleAndReply(c2c("m-seq", "u-seq", "/roll 1d20")));
    try std.testing.expectEqual(@as(usize, 0), harness.qq.replyCount());
    first.deinit();

    var second = try LiveApp.init(&harness, dir_path);
    defer second.deinit();
    try std.testing.expect(harness.qq.replyCount() >= 1);
    try std.testing.expectEqual(@as(i32, 1), harness.qq.replySeqAt(0).?);
}

test "duplicate inbound after restart does not re-call the model" {
    const io = std.testing.io;
    var harness = try Harness.start(std.testing.allocator, io);
    defer harness.deinit();
    try harness.serve();
    try harness.deepseek.enqueue(.{ .json = "first-answer" });

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buf: [128]u8 = undefined;
    const dir_path = try dataDir(&tmp, &dir_buf);

    const message = c2c("m-dup", "u-dup", "hello");
    var first = try LiveApp.init(&harness, dir_path);
    try first.app.handleAndReply(message);
    try std.testing.expectEqual(@as(u32, 1), harness.deepseek.calls.load(.seq_cst));
    first.deinit();

    var second = try LiveApp.init(&harness, dir_path);
    defer second.deinit();
    try second.app.handleAndReply(message);
    try std.testing.expectEqual(@as(u32, 1), harness.deepseek.calls.load(.seq_cst));
    try std.testing.expectEqual(@as(u32, 0), second.app.model_calls);
}

test "journal replay restores the committed reply without a second model call" {
    const io = std.testing.io;
    var harness = try Harness.start(std.testing.allocator, io);
    defer harness.deinit();
    try harness.serve();
    try harness.deepseek.enqueue(.{ .json = "journal-answer" });

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buf: [128]u8 = undefined;
    const dir_path = try dataDir(&tmp, &dir_buf);

    const message = c2c("m-journal", "u-journal", "remember this");
    var first = try LiveApp.init(&harness, dir_path);
    try first.app.handleAndReply(message);
    first.deinit();
    try removeSnapshots(io, dir_path);

    var second = try LiveApp.init(&harness, dir_path);
    defer second.deinit();
    try second.app.handleAndReply(message);
    try std.testing.expectEqual(@as(u32, 1), harness.deepseek.calls.load(.seq_cst));
    try std.testing.expectEqual(@as(u32, 0), second.app.model_calls);
}

test "restart does not reroll a completed roll" {
    const io = std.testing.io;
    var harness = try Harness.start(std.testing.allocator, io);
    defer harness.deinit();
    try harness.serve();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buf: [128]u8 = undefined;
    const dir_path = try dataDir(&tmp, &dir_buf);

    const message = c2c("m-roll-keep", "u-roll-keep", "/roll 1d20");
    var first = try LiveApp.init(&harness, dir_path);
    try first.app.handleAndReply(message);
    const reply = try std.testing.allocator.dupe(u8, harness.qq.lastReplyContent().?);
    defer std.testing.allocator.free(reply);
    const total = first.app.games.table_rules.last_roll.?.total;
    first.deinit();

    var second = try LiveApp.init(&harness, dir_path);
    defer second.deinit();
    try std.testing.expectEqual(total, second.app.games.table_rules.last_roll.?.total);
    try second.app.handleAndReply(message);
    try std.testing.expectEqual(total, second.app.games.table_rules.last_roll.?.total);
    try std.testing.expectEqualStrings(reply, harness.qq.lastReplyContent().?);
}

test "restart does not re-call the model for a completed deliberation" {
    const io = std.testing.io;
    var harness = try Harness.start(std.testing.allocator, io);
    defer harness.deinit();
    try harness.serve();
    try harness.deepseek.enqueue(.{ .json = "kept-deliberation" });

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buf: [128]u8 = undefined;
    const dir_path = try dataDir(&tmp, &dir_buf);

    var first = try LiveApp.init(&harness, dir_path);
    try first.app.handleAndReply(c2c("m-think-1", "u-think", "look around"));
    try std.testing.expectEqual(@as(u32, 1), harness.deepseek.calls.load(.seq_cst));
    first.deinit();

    var second = try LiveApp.init(&harness, dir_path);
    defer second.deinit();
    try second.app.handleAndReply(c2c("m-think-2", "u-think", "look around"));
    try std.testing.expectEqual(@as(u32, 1), harness.deepseek.calls.load(.seq_cst));
    try std.testing.expectEqual(@as(u32, 0), second.app.model_calls);
    try std.testing.expectEqualStrings("kept-deliberation", harness.qq.lastReplyContent().?);
}

test "parsed qq-api C2C fixture still maps onto the real inbound type" {
    var parsed = try qq_api.parseEvent(std.testing.allocator, qq_api.fixtures.c2c_message_create);
    defer parsed.deinit();
    const message = qq_bot.live.inboundFromEvent(&parsed).?;
    try std.testing.expect(message.kind == .c2c);
    try std.testing.expectEqualStrings("USEROPENID", message.user_openid);
}

fn waitResume(io: Io, mock: *qq_mock.Mock) !void {
    var spins: usize = 0;
    while (!mock.resumed.load(.seq_cst)) {
        if (spins > 400) return error.Timeout;
        try Io.sleep(io, .fromMilliseconds(10), .awake);
        spins += 1;
    }
}

fn waitCommittedSeq(io: Io, app: *qq_bot.app.App, seq: i64) !void {
    var spins: usize = 0;
    while (app.committed_seq != seq) {
        if (spins > 400) return error.Timeout;
        try Io.sleep(io, .fromMilliseconds(10), .awake);
        spins += 1;
    }
}

test "malformed dispatch is skipped and resume advances past it" {
    var threaded: std.Io.Threaded = .init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var harness = try Harness.start(std.testing.allocator, io);
    defer harness.deinit();
    try harness.serve();
    try harness.deepseek.enqueue(.{ .json = "pong-after-bad" });

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buf: [128]u8 = undefined;
    const dir_path = try dataDir(&tmp, &dir_buf);

    var live = try LiveApp.init(&harness, dir_path);
    defer live.deinit();
    var runner = Runner{ .app = &live.app };
    const thread = try std.Thread.spawn(.{}, Runner.run, .{&runner});
    defer stopRunner(&harness, &live.app, thread);

    try waitFlag(io, &harness.qq.identified);
    try harness.qq.injectMalformedC2c("m-bad");
    const bad_seq = harness.qq.last_dispatch_seq.load(.seq_cst);
    try std.testing.expect(bad_seq > 0);
    try harness.qq.injectC2c("m-good", "u-good", "hello table");
    try waitReplies(io, &harness.qq, 1);
    const good_seq = harness.qq.last_dispatch_seq.load(.seq_cst);
    try std.testing.expect(good_seq > bad_seq);
    try waitCommittedSeq(io, &live.app, good_seq);
    try std.testing.expectEqualStrings("pong-after-bad", harness.qq.lastReplyContent().?);

    harness.qq.resumed.store(false, .seq_cst);
    harness.qq.identified.store(false, .seq_cst);
    try harness.qq.dropWebsocket();
    try waitResume(io, &harness.qq);
    try std.testing.expect(harness.qq.resume_session_ok.load(.seq_cst));
    try std.testing.expect(harness.qq.resume_seq.load(.seq_cst) > bad_seq);
    try std.testing.expectEqual(good_seq, harness.qq.resume_seq.load(.seq_cst));
    if (runner.err) |err| return err;
}

test "reconnect after a durable commit resumes from the last committed seq" {
    var threaded: std.Io.Threaded = .init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var harness = try Harness.start(std.testing.allocator, io);
    defer harness.deinit();
    try harness.serve();
    try harness.deepseek.enqueue(.{ .json = "pong-from-mock" });

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buf: [128]u8 = undefined;
    const dir_path = try dataDir(&tmp, &dir_buf);

    var live = try LiveApp.init(&harness, dir_path);
    defer live.deinit();
    var runner = Runner{ .app = &live.app };
    const thread = try std.Thread.spawn(.{}, Runner.run, .{&runner});
    defer stopRunner(&harness, &live.app, thread);

    try waitFlag(io, &harness.qq.identified);
    try harness.qq.injectC2c("m-resume", "u-resume", "hello table");
    try waitReplies(io, &harness.qq, 1);
    const committed = harness.qq.last_dispatch_seq.load(.seq_cst);
    try std.testing.expect(committed > 0);
    try waitCommittedSeq(io, &live.app, committed);

    harness.qq.resumed.store(false, .seq_cst);
    harness.qq.identified.store(false, .seq_cst);
    try harness.qq.dropWebsocket();
    try waitResume(io, &harness.qq);
    try std.testing.expect(harness.qq.resume_session_ok.load(.seq_cst));
    try std.testing.expectEqual(committed, harness.qq.resume_seq.load(.seq_cst));
    if (runner.err) |err| return err;
}

test "restart restores the committed watermark and resumes" {
    var threaded: std.Io.Threaded = .init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var harness = try Harness.start(std.testing.allocator, io);
    defer harness.deinit();
    try harness.serve();
    try harness.deepseek.enqueue(.{ .json = "pong-from-mock" });

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buf: [128]u8 = undefined;
    const dir_path = try dataDir(&tmp, &dir_buf);

    var committed: i64 = 0;
    {
        var live = try LiveApp.init(&harness, dir_path);
        defer live.deinit();
        var runner = Runner{ .app = &live.app };
        const thread = try std.Thread.spawn(.{}, Runner.run, .{&runner});
        defer stopRunner(&harness, &live.app, thread);

        try waitFlag(io, &harness.qq.identified);
        try harness.qq.injectC2c("m-restart-resume", "u-restart-resume", "hello table");
        try waitReplies(io, &harness.qq, 1);
        committed = harness.qq.last_dispatch_seq.load(.seq_cst);
        try waitCommittedSeq(io, &live.app, committed);
        if (runner.err) |err| return err;
    }

    harness.qq.resumed.store(false, .seq_cst);
    harness.qq.identified.store(false, .seq_cst);
    harness.qq.resume_seq.store(-1, .seq_cst);
    harness.qq.resume_session_ok.store(false, .seq_cst);

    var live = try LiveApp.init(&harness, dir_path);
    defer live.deinit();
    try std.testing.expectEqual(@as(?i64, committed), live.app.committed_seq);
    try std.testing.expectEqualStrings("e2e-session", live.app.gateway_session);
    var runner = Runner{ .app = &live.app };
    const thread = try std.Thread.spawn(.{}, Runner.run, .{&runner});
    defer stopRunner(&harness, &live.app, thread);

    try waitResume(io, &harness.qq);
    try std.testing.expect(harness.qq.resume_session_ok.load(.seq_cst));
    try std.testing.expectEqual(committed, harness.qq.resume_seq.load(.seq_cst));
    if (runner.err) |err| return err;
}

fn snapshotExists(io: Io, dir_path: []const u8) !bool {
    var cwd = Io.Dir.cwd();
    var dir = try cwd.openDir(io, dir_path, .{});
    defer dir.close(io);
    const bytes = dir.readFileAlloc(io, "snapshot.json", std.testing.allocator, .limited(4 * 1024 * 1024)) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => |e| return e,
    };
    defer std.testing.allocator.free(bytes);
    return bytes.len > 0;
}

test "SIGTERM stops the websocket runtime and persists a final snapshot" {
    var threaded: std.Io.Threaded = .init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var harness = try Harness.start(std.testing.allocator, io);
    defer harness.deinit();
    try harness.serve();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buf: [128]u8 = undefined;
    const dir_path = try dataDir(&tmp, &dir_buf);

    var live = try LiveApp.init(&harness, dir_path);
    defer live.deinit();
    var runner = Runner{ .app = &live.app };
    const thread = try std.Thread.spawn(.{}, Runner.run, .{&runner});
    errdefer stopRunner(&harness, &live.app, thread);

    try waitFlag(io, &harness.qq.identified);
    try std.posix.raise(.TERM);
    try waitFlag(io, &runner.done);
    thread.join();
    if (runner.err) |err| return err;
    try std.testing.expect(try snapshotExists(io, dir_path));
}

test "SIGINT stops the websocket runtime and persists a final snapshot" {
    var threaded: std.Io.Threaded = .init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var harness = try Harness.start(std.testing.allocator, io);
    defer harness.deinit();
    try harness.serve();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buf: [128]u8 = undefined;
    const dir_path = try dataDir(&tmp, &dir_buf);

    var live = try LiveApp.init(&harness, dir_path);
    defer live.deinit();
    var runner = Runner{ .app = &live.app };
    const thread = try std.Thread.spawn(.{}, Runner.run, .{&runner});
    errdefer stopRunner(&harness, &live.app, thread);

    try waitFlag(io, &harness.qq.identified);
    try std.posix.raise(.INT);
    try waitFlag(io, &runner.done);
    thread.join();
    if (runner.err) |err| return err;
    try std.testing.expect(try snapshotExists(io, dir_path));
}

test "websocket signal path reports a failed final snapshot" {
    var threaded: std.Io.Threaded = .init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var harness = try Harness.start(std.testing.allocator, io);
    defer harness.deinit();
    try harness.serve();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buf: [128]u8 = undefined;
    const dir_path = try dataDir(&tmp, &dir_buf);
    const blocker = try std.fmt.allocPrint(std.testing.allocator, "{s}/not-a-dir", .{dir_path});
    defer std.testing.allocator.free(blocker);

    var live = try LiveApp.init(&harness, dir_path);
    var runner = Runner{ .app = &live.app };
    const thread = try std.Thread.spawn(.{}, Runner.run, .{&runner});
    errdefer stopRunner(&harness, &live.app, thread);

    try waitFlag(io, &harness.qq.identified);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = blocker, .data = "x" });
    live.app.runtime.data_dir = blocker;
    try std.posix.raise(.TERM);
    try waitFlag(io, &runner.done);
    thread.join();
    try std.testing.expect(runner.err != null);
    live.app.persist_on_deinit = false;
    live.deinit();
}
