//! Application wiring: WebSocket runner, optional Webhook server, and replies.
//!
//! Transport primitives come from `packages/qq-api`. Actors are keyed by
//! `(chat_type, openid)`, never Gateway `session_id`.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const config = @import("config.zig");
const ports = @import("ports.zig");
const router = @import("router.zig");
const session_mod = @import("session.zig");
const live = @import("live.zig");
const trpg = @import("trpg/engine.zig");
const aggregate = @import("trpg/aggregate.zig");
const dedup_mod = @import("runtime/dedup.zig");
const outbox_mod = @import("runtime/outbox.zig");
const persist = @import("runtime/persist.zig");
const clock_mod = @import("runtime/clock.zig");
const actor_mod = @import("runtime/actor.zig");
const log_mod = @import("runtime/log.zig");
const observe = @import("runtime/observe.zig");
const deliberation_mod = @import("runtime/thinking.zig");
const tool_tree = @import("trpg/tools.zig");
const events = @import("runtime/events.zig");
const qq_api = @import("qq_api");

pub const CrashPoint = enum {
    none,
    after_intent,
    after_commit_before_send,
    after_send_before_ack,
    after_resolve,
};

pub const MockQq = struct {
    allocator: Allocator,
    sends: std.ArrayList(Send) = .empty,
    attempts: std.ArrayList(Send) = .empty,
    received: std.StringHashMap(void),
    fail_sends: u32 = 0,
    reject_code: ?i64 = null,
    reject_left: u32 = 0,

    pub const Send = struct {
        message_id: []u8,
        content: []u8,
        msg_seq: i32,
    };

    pub fn init(allocator: Allocator) MockQq {
        return .{
            .allocator = allocator,
            .received = std.StringHashMap(void).init(allocator),
        };
    }

    pub fn deinit(self: *MockQq) void {
        freeSends(self.allocator, &self.sends);
        freeSends(self.allocator, &self.attempts);
        var it = self.received.iterator();
        while (it.next()) |entry| self.allocator.free(entry.key_ptr.*);
        self.received.deinit();
        self.* = undefined;
    }

    fn freeSends(allocator: Allocator, list: *std.ArrayList(Send)) void {
        for (list.items) |send| {
            allocator.free(send.message_id);
            allocator.free(send.content);
        }
        list.deinit(allocator);
    }

    pub fn noteReceived(self: *MockQq, message_id: []const u8) Allocator.Error!void {
        if (self.received.contains(message_id)) return;
        const owned = try self.allocator.dupe(u8, message_id);
        errdefer self.allocator.free(owned);
        try self.received.put(owned, {});
    }

    pub fn qq(self: *MockQq) ports.Qq {
        return .{ .ptr = self, .replyFn = reply };
    }

    fn reply(ptr: *anyopaque, target: ports.ReplyTarget, content: []const u8, msg_seq: i32) ports.QqError!ports.ReplyOutcome {
        const self: *MockQq = @ptrCast(@alignCast(ptr));
        if (!self.received.contains(target.message_id)) return error.InvalidPayload;
        try self.attempts.append(self.allocator, .{
            .message_id = try self.allocator.dupe(u8, target.message_id),
            .content = try self.allocator.dupe(u8, content),
            .msg_seq = msg_seq,
        });
        if (self.fail_sends > 0) {
            self.fail_sends -= 1;
            return error.SendFailed;
        }
        if (self.reject_code) |code| {
            if (self.reject_left > 0) {
                self.reject_left -= 1;
                if (self.reject_left == 0) self.reject_code = null;
                return .{ .sent = false, .http_status = 200, .err_code = code };
            }
        }
        try self.sends.append(self.allocator, .{
            .message_id = try self.allocator.dupe(u8, target.message_id),
            .content = try self.allocator.dupe(u8, content),
            .msg_seq = msg_seq,
        });
        return .{ .sent = true };
    }
};

pub const App = struct {
    allocator: Allocator,
    io: Io,
    runtime: config.Runtime,
    secrets: config.Secrets,
    sessions: session_mod.SessionStore,
    games: aggregate.Store,
    content: live.ContentAdapter = .{},
    model_adapter: ?live.ModelAdapter = null,
    trpg_live: trpg.Live = .{},
    qq_session: ?*live.Session = null,
    qq_adapter: live.QqAdapter = undefined,
    mock_qq: MockQq = undefined,
    mock_model: router.MockModel = .{},
    mock_content: router.MockContent = .{},
    offline: bool = false,
    ctx: router.Context = undefined,
    dedup: dedup_mod.Store,
    outbox: outbox_mod.Outbox,
    clock: clock_mod.RealClock,
    mailbox: actor_mod.Mailbox,
    pending: std.StringHashMap(router.PendingNav),
    event_log: log_mod.Log,
    intents: std.ArrayList([]u8) = .empty,
    gateway: ?*live.Gateway = null,
    webhook_server: ?*live.webhook.Server = null,
    handler_error: ?anyerror = null,
    committed_seq: ?i64 = null,
    gateway_session: []u8 = &.{},
    deliberation: deliberation_mod.Store,
    model_calls: u32 = 0,
    tools: tool_tree.Store,
    crash_point: CrashPoint = .none,
    persist_on_deinit: bool = true,
    persist_failed: bool = false,
    stop_mutex: Io.Mutex = .init,
    transport_live: std.atomic.Value(bool) = .init(false),
    stop_requested: std.atomic.Value(bool) = .init(false),
    stop_watch_done: std.atomic.Value(bool) = .init(false),
    stop_error: ?anyerror = null,

    pub fn init(
        allocator: Allocator,
        io: Io,
        environ: std.process.Environ,
        runtime: config.Runtime,
        secrets: config.Secrets,
    ) !App {
        const qq_session = try live.Session.create(allocator, io, .{
            .app_id = secrets.app_id,
            .client_secret = secrets.app_secret,
        }, runtime.qq_api_base);
        errdefer qq_session.destroy();

        var app = try blank(allocator, io, runtime, secrets);
        app.persist_on_deinit = false;
        errdefer deinitApp(&app);
        app.qq_session = qq_session;
        app.model_adapter = try live.ModelAdapter.init(allocator, io, environ, runtime);
        app.bindLive();
        app.bindObserve();
        try app.restore();
        app.persist_on_deinit = true;
        return app;
    }

    pub fn initOffline(allocator: Allocator, io: Io, runtime: config.Runtime) !App {
        var app = try blank(allocator, io, runtime, .{
            .app_id = "test",
            .app_secret = "test",
            .deepseek_api_key = "test",
        });
        app.persist_on_deinit = false;
        errdefer deinitApp(&app);
        app.offline = true;
        app.mock_qq = MockQq.init(allocator);
        app.bindOffline();
        app.bindObserve();
        try app.restore();
        app.persist_on_deinit = true;
        return app;
    }

    fn blank(allocator: Allocator, io: Io, runtime: config.Runtime, secrets: config.Secrets) !App {
        return .{
            .allocator = allocator,
            .io = io,
            .runtime = runtime,
            .secrets = secrets,
            .sessions = session_mod.SessionStore.init(allocator, runtime.max_session_turns),
            .games = aggregate.Store.init(allocator, runtime.prng_seed, runtime.action_timeout_ms, runtime.action_char_limit),
            .dedup = dedup_mod.Store.init(allocator),
            .outbox = outbox_mod.Outbox.init(allocator, runtime.outbox_max_chars, runtime.outbox_min_interval_ms),
            .clock = .{ .io = io },
            .mailbox = actor_mod.Mailbox.init(allocator),
            .pending = std.StringHashMap(router.PendingNav).init(allocator),
            .event_log = try log_mod.Log.open(allocator, io, runtime.data_dir, runtime.log_segment_records),
            .deliberation = deliberation_mod.Store.init(allocator),
            .tools = tool_tree.Store.init(allocator),
        };
    }

    pub fn deinit(self: *App) !void {
        var persist_err: ?anyerror = null;
        if (self.persist_on_deinit) {
            self.persistFinalSnapshot() catch |err| {
                persist_err = err;
            };
        }
        self.release();
        observe.unbind();
        if (persist_err) |err| return err;
    }

    fn release(self: *App) void {
        if (self.model_adapter) |*adapter| adapter.deinit();
        if (self.offline) self.mock_qq.deinit();
        self.sessions.deinit();
        self.games.deinit();
        self.dedup.deinit();
        self.outbox.deinit();
        self.mailbox.deinit();
        self.pending.deinit();
        self.event_log.deinit();
        self.deliberation.deinit();
        self.tools.deinit();
        for (self.intents.items) |intent| self.allocator.free(intent);
        self.intents.deinit(self.allocator);
        if (self.gateway_session.len > 0) self.allocator.free(self.gateway_session);
        if (self.qq_session) |session| session.destroy();
        self.* = undefined;
    }

    pub fn requestStop(self: *App) !void {
        self.stop_requested.store(true, .release);
        self.stop_mutex.lockUncancelable(self.io);
        defer self.stop_mutex.unlock(self.io);
        if (self.gateway) |gateway| gateway.stop();
        if (self.webhook_server) |server| try server.stop();
    }

    fn publishGateway(self: *App, gateway: *live.Gateway) void {
        self.stop_mutex.lockUncancelable(self.io);
        defer self.stop_mutex.unlock(self.io);
        self.gateway = gateway;
        self.transport_live.store(true, .release);
    }

    fn unpublishGateway(self: *App) void {
        self.stop_mutex.lockUncancelable(self.io);
        defer self.stop_mutex.unlock(self.io);
        self.gateway = null;
        self.transport_live.store(false, .release);
    }

    fn publishWebhook(self: *App, server: *live.webhook.Server) void {
        self.stop_mutex.lockUncancelable(self.io);
        defer self.stop_mutex.unlock(self.io);
        self.webhook_server = server;
        self.transport_live.store(true, .release);
    }

    fn unpublishWebhook(self: *App) void {
        self.stop_mutex.lockUncancelable(self.io);
        defer self.stop_mutex.unlock(self.io);
        self.webhook_server = null;
        self.transport_live.store(false, .release);
    }

    fn persistFinalSnapshot(self: *App) !void {
        self.persistNow() catch |err| {
            observe.logError("final snapshot failed", err) catch |log_err| return log_err;
            return err;
        };
    }

    fn bindLive(self: *App) void {
        self.qq_adapter = .{ .session = self.qq_session.? };
        self.ctx = self.makeContext(self.content.content(), self.model_adapter.?.model());
    }

    fn bindOffline(self: *App) void {
        self.ctx = self.makeContext(self.mock_content.content(), self.mock_model.model());
    }

    fn ensureBound(self: *App) void {
        if (self.offline) self.bindOffline() else self.bindLive();
    }

    fn bindObserve(self: *App) void {
        observe.bind(self.io, &.{
            self.secrets.app_secret,
            self.secrets.deepseek_api_key,
        });
    }

    fn makeContext(self: *App, content: ports.Content, model: ports.Model) router.Context {
        return .{
            .allocator = self.allocator,
            .bot_name = self.runtime.bot_name,
            .content = content,
            .model = model,
            .engines = self.trpg_live.engines(),
            .sessions = &self.sessions,
            .games = &self.games,
            .clock = self.clock.clock(),
            .pending = &self.pending,
            .log_message_bodies = self.runtime.log_message_bodies,
            .persist_delete = self.runtime.persist_delete,
            .deliberation = &self.deliberation,
            .event_log = &self.event_log,
            .model_calls = &self.model_calls,
            .tools = &self.tools,
            .crash_after_resolve = self.crash_point == .after_resolve,
        };
    }

    fn qqPort(self: *App) ports.Qq {
        if (self.offline) return self.mock_qq.qq();
        return self.qq_adapter.qq();
    }

    pub fn run(self: *App) !void {
        self.stop_requested.store(false, .release);
        self.stop_watch_done.store(false, .release);
        self.stop_error = null;
        stop_signal_received.store(false, .release);
        installStopSignals();
        defer restoreStopSignals();

        var watch = StopWatch{ .app = self };
        const watch_thread = try std.Thread.spawn(.{}, StopWatch.loop, .{&watch});
        var watch_joined = false;
        defer if (!watch_joined) {
            self.stop_watch_done.store(true, .release);
            watch_thread.join();
        };

        const transport_result = switch (self.runtime.transport) {
            .websocket => self.runWebsocket(),
            .webhook => self.runWebhook(),
        };
        self.stop_watch_done.store(true, .release);
        watch_thread.join();
        watch_joined = true;
        if (self.stop_error) |err| {
            transport_result catch |transport_err| {
                observe.logError("runtime stopped", transport_err) catch |log_err| return log_err;
            };
            try self.persistFinalSnapshot();
            return err;
        }
        try transport_result;
        if (stop_signal_received.load(.acquire) or self.stop_requested.load(.acquire)) {
            try self.persistFinalSnapshot();
        }
    }

    fn runWebsocket(self: *App) !void {
        var gateway = live.Gateway{
            .allocator = self.allocator,
            .io = self.io,
            .http = &self.qq_session.?.http,
            .tokens = &self.qq_session.?.tokens,
            .api_base = self.runtime.qq_api_base,
            .options = .{
                .intents = self.runtime.intents,
                .shard = .{ self.runtime.shard_id, self.runtime.shard_count },
                .handler = onGatewayEvent,
                .skip_handler = onGatewaySkip,
                .handler_ctx = self,
                .reconnect_backoff_ms = self.runtime.reconnect_backoff_ms,
                .gateway_fetch_min_interval_ms = self.runtime.gateway_fetch_min_interval_ms,
            },
        };
        defer gateway.deinit();
        self.publishGateway(&gateway);
        defer self.unpublishGateway();
        if (self.stop_requested.load(.acquire) or stop_signal_received.load(.acquire)) gateway.stop();
        if (self.gateway_session.len > 0) {
            gateway.session_id = try self.allocator.dupe(u8, self.gateway_session);
            gateway.last_seq = self.committed_seq;
            if (self.committed_seq) |seq| gateway.commitSeq(seq);
        }
        try gateway.run();
        if (self.handler_error) |err| {
            try observe.logError("handler stopped", err);
            return err;
        }
    }

    fn runWebhook(self: *App) !void {
        var server = try live.webhook.Server.listen(self.allocator, self.io, .{
            .secret = self.secrets.app_secret,
            .app_id = self.secrets.app_id,
            .handler = onWebhookEvent,
            .handler_ctx = self,
        }, self.runtime.webhook_bind, self.runtime.webhook_port);
        defer server.deinit();
        self.publishWebhook(&server);
        defer self.unpublishWebhook();
        if (self.stop_requested.load(.acquire) or stop_signal_received.load(.acquire)) try server.stop();
        server.serve() catch |serve_err| {
            server.stop() catch |stop_err| {
                self.logStopFailure(stop_err);
            };
            return serve_err;
        };
        server.stop() catch |stop_err| {
            if (self.handler_error) |err| {
                self.logStopFailure(stop_err);
                try observe.logError("handler stopped", err);
                return err;
            }
            return stop_err;
        };
        if (self.handler_error) |err| {
            try observe.logError("handler stopped", err);
            return err;
        }
    }

    fn onGatewayEvent(ctx: ?*anyopaque, parsed: *live.ParsedEvent) void {
        const self: *App = @ptrCast(@alignCast(ctx.?));
        const message = live.inboundFromEvent(parsed) orelse return;
        self.handleAndReply(message) catch |err| {
            if (self.containInboundError(err)) return;
        };
    }

    fn onGatewaySkip(ctx: ?*anyopaque, seq: i64) !void {
        const self: *App = @ptrCast(@alignCast(ctx.?));
        if (self.gateway) |gateway| {
            if (gateway.session_id) |sid| {
                try replaceOwned(self.allocator, &self.gateway_session, sid);
            }
        }
        const previous = self.committed_seq;
        self.committed_seq = seq;
        self.persistNow() catch |err| {
            self.committed_seq = previous;
            return self.notePersistFailure(err);
        };
        if (self.gateway) |gateway| gateway.commitSeq(seq);
    }

    fn onWebhookEvent(ctx: ?*anyopaque, parsed: *live.ParsedEvent) bool {
        const self: *App = @ptrCast(@alignCast(ctx.?));
        const message = live.inboundFromEvent(parsed) orelse return true;
        self.handleAndReply(message) catch |err| {
            return !self.containInboundError(err);
        };
        return true;
    }

    fn containInboundError(self: *App, err: anyerror) bool {
        observe.logError("reply failed", err) catch |log_err| {
            if (self.handler_error == null) self.handler_error = log_err;
            if (self.gateway) |gateway| gateway.stop();
            if (self.webhook_server) |server| server.stop() catch |stop_err| {
                self.logStopFailure(stop_err);
            };
            return true;
        };
        if (err != error.OutOfMemory and !self.persist_failed) return false;
        if (self.handler_error == null) self.handler_error = err;
        if (self.gateway) |gateway| gateway.stop();
        if (self.webhook_server) |server| server.stop() catch |stop_err| {
            self.logStopFailure(stop_err);
        };
        return true;
    }

    fn logStopFailure(self: *App, stop_err: anyerror) void {
        observe.logError("webhook stop failed", stop_err) catch |log_err| {
            if (self.handler_error == null) self.handler_error = log_err;
        };
    }

    fn notePersistFailure(self: *App, err: anyerror) anyerror {
        if (err != error.OutOfMemory) self.persist_failed = true;
        return err;
    }

    pub fn handleAndReply(self: *App, message: ports.InboundMessage) !void {
        self.ensureBound();
        try observe.logInbound(message, self.ctx.log_message_bodies);
        if (self.offline) try self.mock_qq.noteReceived(message.message_id);
        var seq_buf: [32]u8 = undefined;
        const keys = try dedupKeys(message, &seq_buf);
        if (self.dedup.lookup(&keys)) |outcome| {
            if (!outcome.acked and !outcome.dropped) {
                if (self.outbox.items.items.len > 0) {
                    try self.drainOutbox();
                } else {
                    try self.sendStored(message, outcome.reply, outcome.msg_seq, &keys);
                }
            }
            try self.publishResumeWatermark(message);
            return;
        }

        const actor_key = try actor_mod.keyFromMessage(self.allocator, message);
        defer self.allocator.free(actor_key);
        if (!try self.mailbox.tryEnter(actor_key)) return;
        defer self.mailbox.leave(actor_key);

        try self.recordIntent("model", message.message_id);
        try self.persistNow();
        if (self.crash_point == .after_intent) return error.SimulatedCrash;
        self.ctx.crash_after_resolve = self.crash_point == .after_resolve;
        if (events.validateRoute(message)) {
            self.settleDue(message) catch |err| {
                if (err == error.OutOfMemory or self.persist_failed or isSendFailure(err)) return err;
                const fallback = try self.ctx.content.render(self.allocator, .copy_internal_error, "", self.runtime.bot_name);
                defer self.allocator.free(fallback);
                try self.commitAndSend(message, keys, fallback);
                try self.publishResumeWatermark(message);
                return;
            };
        }
        const reply = router.handle(&self.ctx, message) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                if (self.persist_failed) return err;
                const fallback = try self.ctx.content.render(self.allocator, .copy_internal_error, "", self.runtime.bot_name);
                defer self.allocator.free(fallback);
                try self.commitAndSend(message, keys, fallback);
                try self.publishResumeWatermark(message);
                return;
            },
        };
        defer self.allocator.free(reply);
        try self.commitAndSend(message, keys, reply);
        try self.publishResumeWatermark(message);
    }

    fn publishResumeWatermark(self: *App, message: ports.InboundMessage) !void {
        if (self.gateway) |gateway| {
            if (gateway.session_id) |sid| {
                try replaceOwned(self.allocator, &self.gateway_session, sid);
            }
        }
        if (message.sequence) |seq| {
            const previous = self.committed_seq;
            self.committed_seq = seq;
            self.persistNow() catch |err| {
                self.committed_seq = previous;
                return err;
            };
            if (self.gateway) |gateway| gateway.commitSeq(seq);
            return;
        }
        try self.persistNow();
    }

    fn commitAndSend(self: *App, message: ports.InboundMessage, keys: [4][]const u8, reply: []const u8) !void {
        try self.dedup.record(&keys, reply);
        try self.recordIntent("qq", message.message_id);
        const commit_payload = try std.fmt.allocPrint(self.allocator, "{s}\t{s}\t{s}\t{s}\t{s}", .{
            keys[0],
            keys[1],
            keys[2],
            keys[3],
            reply,
        });
        defer self.allocator.free(commit_payload);
        _ = self.event_log.append("commit", commit_payload) catch |err| return self.notePersistFailure(err);
        persist.appendJournal(self.io, self.runtime.data_dir, commit_payload) catch |err| return self.notePersistFailure(err);
        try self.outbox.enqueue(.{
            .kind = message.kind,
            .user_openid = message.user_openid,
            .group_openid = message.group_openid,
            .message_id = message.message_id,
        }, reply);
        if (self.outbox.items.items.len > 0) {
            self.dedup.setSeq(&keys, self.outbox.items.items[self.outbox.items.items.len - 1].msg_seq);
        }
        try self.persistNow();
        if (self.crash_point == .after_commit_before_send) return error.SimulatedCrash;
        try self.drainOutbox();
        const outcome = self.dedup.lookup(&keys) orelse return error.SendFailed;
        if (!outcome.acked and !outcome.dropped) return error.SendFailed;
        try self.persistNow();
    }

    fn settleDue(self: *App, message: ports.InboundMessage) !void {
        const key = try session_mod.SessionStore.conversationKey(self.allocator, message);
        defer self.allocator.free(key);
        const session = try self.sessions.open(key);
        const game = self.games.dueOnChannel(key, session.active_game_id, self.clock.clock()) orelse return;
        const reply = try router.finishGameTimeout(&self.ctx, session, game) orelse return;
        defer self.allocator.free(reply);
        try self.outbox.enqueue(.{
            .kind = message.kind,
            .user_openid = message.user_openid,
            .group_openid = message.group_openid,
            .message_id = message.message_id,
        }, reply);
        try self.persistNow();
        try self.drainOutbox();
    }

    fn drainOutbox(self: *App) !void {
        var waited_ms: u64 = 0;
        const interval: u64 = self.outbox.min_interval_ms;
        while (self.outbox.peek()) |item| {
            const now = self.clock.clock().nowMs();
            if (!self.outbox.ready(now)) {
                const elapsed = now - self.outbox.last_send_ms;
                const remain_i = if (elapsed >= interval) 0 else @as(i64, @intCast(interval)) - elapsed;
                const remain: u64 = if (remain_i <= 0) 1 else @intCast(remain_i);
                const budget = interval * (self.outbox.items.items.len + 1) + interval;
                if (waited_ms + remain > budget) return error.OutboxWaitExceeded;
                try Io.sleep(self.io, .fromMilliseconds(@intCast(remain)), .awake);
                waited_ms += remain;
                continue;
            }
            if (item.retries >= send_retry_limit) return error.SendFailed;
            const outcome = try self.qqPort().reply(item.target, item.content, item.msg_seq);
            self.outbox.markSent(now);
            try self.persistNow();
            if (self.crash_point == .after_send_before_ack) return error.SimulatedCrash;
            switch (classifySend(outcome)) {
                .ack => {
                    const sent = self.outbox.pop().?;
                    self.dedup.markAcked(&.{sent.message_id_owned});
                    outbox_mod.freeItem(self.allocator, sent);
                    try self.persistNow();
                },
                .drop => {
                    try observe.logSendRejection(outcome.err_code, outcome.http_status, true);
                    const dropped = self.outbox.pop().?;
                    self.dedup.markDropped(&.{dropped.message_id_owned});
                    outbox_mod.freeItem(self.allocator, dropped);
                    try self.persistNow();
                },
                .retry_later => {
                    try observe.logSendRejection(outcome.err_code, outcome.http_status, false);
                    item.retries += 1;
                    try self.persistNow();
                    if (item.retries >= send_retry_limit) return error.SendFailed;
                },
                .hold => {
                    try observe.logSendRejection(outcome.err_code, outcome.http_status, false);
                    return error.SendFailed;
                },
            }
        }
    }

    fn sendStored(self: *App, message: ports.InboundMessage, content: []const u8, msg_seq: i32, keys: []const []const u8) !void {
        var retries: u32 = 0;
        while (true) {
            const outcome = try self.qqPort().reply(.{
                .kind = message.kind,
                .user_openid = message.user_openid,
                .group_openid = message.group_openid,
                .message_id = message.message_id,
            }, content, msg_seq);
            switch (classifySend(outcome)) {
                .ack => {
                    self.dedup.markAcked(keys);
                    return;
                },
                .drop => {
                    try observe.logSendRejection(outcome.err_code, outcome.http_status, true);
                    self.dedup.markDropped(keys);
                    try self.persistNow();
                    return;
                },
                .retry_later => {
                    try observe.logSendRejection(outcome.err_code, outcome.http_status, false);
                    retries += 1;
                    if (retries >= send_retry_limit) return error.SendFailed;
                },
                .hold => {
                    try observe.logSendRejection(outcome.err_code, outcome.http_status, false);
                    return error.SendFailed;
                },
            }
        }
    }

    fn recordIntent(self: *App, kind: []const u8, key: []const u8) !void {
        const line = try std.fmt.allocPrint(self.allocator, "{s}:{s}", .{ kind, key });
        try self.intents.append(self.allocator, line);
        _ = self.event_log.append("intent", line) catch |err| return self.notePersistFailure(err);
    }

    fn persistNow(self: *App) !void {
        self.persistNowInner() catch |err| return self.notePersistFailure(err);
    }

    fn persistNowInner(self: *App) !void {
        const sessions = try self.sessions.encode(self.allocator);
        defer self.allocator.free(sessions);
        const history = try self.sessions.encodeHistory(self.allocator);
        defer self.allocator.free(history);
        const channels = try self.sessions.encodeChannels(self.allocator);
        defer self.allocator.free(channels);
        const dedup = try self.dedup.encode(self.allocator);
        defer self.allocator.free(dedup);
        const games = try self.games.encode(self.allocator);
        defer self.allocator.free(games);
        const outbox = try self.outbox.encode(self.allocator);
        defer self.allocator.free(outbox);
        const intents = try encodeIntents(self.allocator, self.intents.items);
        defer self.allocator.free(intents);
        const deliberation = try self.deliberation.encode(self.allocator);
        defer self.allocator.free(deliberation);
        const tools = try self.tools.encode(self.allocator);
        defer self.allocator.free(tools);
        const bytes = try persist.encodeSnapshot(self.allocator, .{
            .dedup = dedup,
            .sessions = sessions,
            .games = games,
            .outbox = outbox,
            .gateway_session = self.gateway_session,
            .gateway_seq = self.committed_seq orelse 0,
            .log_seq = if (self.event_log.next_seq == 0) 0 else self.event_log.next_seq - 1,
            .channels = channels,
            .history = history,
            .intents = intents,
            .deliberation = deliberation,
            .tools = tools,
        });
        defer self.allocator.free(bytes);
        try persist.saveAtomic(self.io, self.runtime.data_dir, bytes);
        var it = self.sessions.sessions.iterator();
        while (it.next()) |entry| {
            const session = entry.value_ptr.*;
            if (session.active_game_id) |game_id| {
                try persist.saveChannel(self.io, self.runtime.data_dir, session.key, game_id);
            }
        }
        if (try persist.retainedLogSeq(self.io, self.allocator, self.runtime.data_dir)) |keep_after| {
            try self.event_log.compactSealed(keep_after);
        }
        try persist.boundJournal(self.io, self.runtime.data_dir);
    }

    pub fn restore(self: *App) !void {
        self.ensureBound();
        try persist.recoverJournal(self.io, self.allocator, self.runtime.data_dir);
        var snapshot_seq: u64 = 0;
        if (try persist.loadValid(self.io, self.allocator, self.runtime.data_dir)) |loaded| {
            defer self.allocator.free(loaded.bytes);
            snapshot_seq = loaded.snapshot.log_seq;
            if (loaded.snapshot.sessions.len > 0) try self.sessions.load(loaded.snapshot.sessions);
            if (loaded.snapshot.history.len > 0 and loaded.snapshot.sessions.len == 0) try self.sessions.load(loaded.snapshot.history);
            if (loaded.snapshot.channels.len > 0) try self.sessions.loadChannels(loaded.snapshot.channels);
            if (loaded.snapshot.games.len > 0) try self.games.load(loaded.snapshot.games);
            if (loaded.snapshot.dedup.len > 0) try self.dedup.load(loaded.snapshot.dedup);
            if (loaded.snapshot.outbox.len > 0) try self.outbox.load(loaded.snapshot.outbox);
            if (loaded.snapshot.intents.len > 0) try loadIntents(self, loaded.snapshot.intents);
            if (loaded.snapshot.deliberation.len > 0) try self.deliberation.load(loaded.snapshot.deliberation);
            if (loaded.snapshot.tools.len > 0) try self.tools.load(loaded.snapshot.tools);
            if (loaded.snapshot.gateway_session.len > 0) {
                try replaceOwned(self.allocator, &self.gateway_session, loaded.snapshot.gateway_session);
            }
            if (loaded.snapshot.gateway_seq != 0) self.committed_seq = loaded.snapshot.gateway_seq;
        }
        var replay = Replay{ .app = self };
        try self.event_log.replayAfter(self.allocator, snapshot_seq, &replay);
        if (self.offline) {
            for (self.outbox.items.items) |item| try self.mock_qq.noteReceived(item.target.message_id);
        }
        self.drainOutbox() catch |err| {
            if (!isSendFailure(err)) return err;
            try observe.logError("restore send failed", err);
        };
    }
};

const send_retry_limit: u32 = 3;

const SendClass = enum { ack, drop, retry_later, hold };

fn classifySend(outcome: ports.ReplyOutcome) SendClass {
    if (outcome.sent) return .ack;
    if (outcome.err_code) |code| {
        if (code == 40054005) return .ack;
        if (isRetryLater(code)) return .retry_later;
        if (isPermanentDrop(code)) return .drop;
    }
    if (outcome.http_status == 429) return .retry_later;
    return .hold;
}

fn isRetryLater(code: i64) bool {
    return code == 40054006 or code == 40034004 or code == 50055001 or code == 50055002 or code == 50055006;
}

fn isPermanentDrop(code: i64) bool {
    return switch (code) {
        40054004, 40034101, 40054003, 40054013, 40054002, 40054008, 40034005, 304103, 40034026, 40034128, 40034122, 40034145, 40034146, 40034006, 40054007, 40054017, 40054018, 40054010, 22006, 304061 => true,
        else => false,
    };
}

const Replay = struct {
    app: *App,

    pub fn visit(replay: *@This(), kind: []const u8, payload: []const u8) !void {
        if (std.mem.eql(u8, kind, "deliberation")) {
            try replayDeliberation(replay.app, payload);
            return;
        }
        if (std.mem.eql(u8, kind, "intent")) {
            try rememberIntent(replay.app, payload);
            return;
        }
        if (std.mem.eql(u8, kind, "commit")) {
            try replayCommit(replay.app, payload);
        }
    }
};

fn replayDeliberation(app: *App, payload: []const u8) !void {
    const first = std.mem.indexOfScalar(u8, payload, '\t') orelse return error.CorruptLog;
    const rest = payload[first + 1 ..];
    if (std.mem.indexOfScalar(u8, rest, '\t')) |second| {
        const kind = std.meta.stringToEnum(deliberation_mod.Kind, rest[0..second]) orelse .narration_plan;
        try app.deliberation.recordKind(payload[0..first], kind, rest[second + 1 ..]);
    } else {
        try app.deliberation.record(payload[0..first], rest);
    }
}

fn replayCommit(app: *App, payload: []const u8) !void {
    var parts = std.mem.splitScalar(u8, payload, '\t');
    const event_id = parts.next() orelse return error.CorruptLog;
    if (event_id.len == 0) return error.CorruptLog;
    const msg_id = parts.next() orelse return error.CorruptLog;
    const msg_idx = parts.next() orelse return error.CorruptLog;
    const seq_key = parts.next() orelse return error.CorruptLog;
    const reply = parts.rest();
    const keys = [_][]const u8{ event_id, msg_id, msg_idx, seq_key };
    if (app.dedup.lookup(&keys) != null) return;
    try app.dedup.record(&keys, if (reply.len > 0) reply else "");
}

fn dedupKeys(message: ports.InboundMessage, seq_buf: *[32]u8) ![4][]const u8 {
    var keys = [_][]const u8{ message.event_id, message.message_id, message.msg_idx, "" };
    if (message.inbound_msg_seq) |seq| {
        keys[3] = try std.fmt.bufPrint(seq_buf, "seq:{d}", .{seq});
    }
    return keys;
}

fn rememberIntent(app: *App, payload: []const u8) !void {
    for (app.intents.items) |intent| {
        if (std.mem.eql(u8, intent, payload)) return;
    }
    try app.intents.append(app.allocator, try app.allocator.dupe(u8, payload));
}

fn loadIntents(app: *App, bytes: []const u8) !void {
    var lines = std.mem.splitScalar(u8, bytes, '\n');
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        try rememberIntent(app, line);
    }
}

fn encodeIntents(allocator: Allocator, intents: []const []u8) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    for (intents) |intent| {
        try out.appendSlice(allocator, intent);
        try out.append(allocator, '\n');
    }
    return out.toOwnedSlice(allocator);
}

fn replaceOwned(allocator: Allocator, current: *[]u8, next: []const u8) Allocator.Error!void {
    const owned = try allocator.dupe(u8, next);
    if (current.len > 0) allocator.free(current.*);
    current.* = owned;
}

fn isSendFailure(err: anyerror) bool {
    return err == error.SendFailed or err == error.InvalidPayload;
}

var stop_signal_received = std.atomic.Value(bool).init(false);
var old_sigterm: std.posix.Sigaction = undefined;
var old_sigint: std.posix.Sigaction = undefined;
var stop_signals_installed = false;

fn onStopSignal(_: std.posix.SIG) callconv(.c) void {
    stop_signal_received.store(true, .release);
}

fn installStopSignals() void {
    const act: std.posix.Sigaction = .{
        .handler = .{ .handler = onStopSignal },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };
    std.posix.sigaction(.TERM, &act, &old_sigterm);
    std.posix.sigaction(.INT, &act, &old_sigint);
    stop_signals_installed = true;
}

fn restoreStopSignals() void {
    if (!stop_signals_installed) return;
    std.posix.sigaction(.TERM, &old_sigterm, null);
    std.posix.sigaction(.INT, &old_sigint, null);
    stop_signals_installed = false;
}

const StopWatch = struct {
    app: *App,

    fn loop(watch: *StopWatch) void {
        var stop_sent = false;
        while (!watch.app.stop_watch_done.load(.acquire)) {
            if (stop_signal_received.load(.acquire) and (!stop_sent or watch.app.stop_error != null)) {
                watch.app.requestStop() catch |err| {
                    watch.app.stop_error = err;
                    watch.app.io.sleep(.fromMilliseconds(10), .awake) catch return;
                    continue;
                };
                stop_sent = true;
            }
            watch.app.io.sleep(.fromMilliseconds(10), .awake) catch |err| {
                if (watch.app.stop_error == null) watch.app.stop_error = err;
                if (stop_signal_received.load(.acquire) and !stop_sent) {
                    watch.app.requestStop() catch |stop_err| {
                        watch.app.stop_error = stop_err;
                    };
                }
                return;
            };
        }
    }
};

fn deinitApp(app: *App) void {
    app.deinit() catch |err| {
        std.debug.panic("App.deinit failed: {s}", .{@errorName(err)});
    };
}

fn testRuntime(data_dir: []const u8) config.Runtime {
    return .{
        .data_dir = data_dir,
        .outbox_min_interval_ms = 0,
        .max_session_turns = 8,
    };
}

fn productionRuntime(data_dir: []const u8) config.Runtime {
    var runtime = testRuntime(data_dir);
    runtime.outbox_min_interval_ms = 400;
    return runtime;
}

const expire_timeout_ms: u32 = 2_000;
const expire_wait_ms: u64 = 2_200;

test "restore fails closed when both snapshots are corrupt" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_path = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer std.testing.allocator.free(dir_path);
    const runtime = testRuntime(dir_path);
    {
        var app = try App.initOffline(std.testing.allocator, io, runtime);
        defer deinitApp(&app);
        try app.handleAndReply(.{
            .kind = .c2c,
            .message_id = "m-help",
            .content = "/help",
            .user_openid = "u1",
            .event_id = "e-help",
        });
    }
    const current = try std.fmt.allocPrint(std.testing.allocator, "{s}/snapshot.json", .{dir_path});
    defer std.testing.allocator.free(current);
    const previous = try std.fmt.allocPrint(std.testing.allocator, "{s}/snapshot.prev", .{dir_path});
    defer std.testing.allocator.free(previous);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = current, .data = "bad" });
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = previous, .data = "also-bad" });
    try std.testing.expectError(error.CorruptSnapshot, App.initOffline(std.testing.allocator, io, runtime));
}

test "duplicate inbound after restart returns the original reply" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_path = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer std.testing.allocator.free(dir_path);
    const runtime = testRuntime(dir_path);
    const message = ports.InboundMessage{
        .kind = .c2c,
        .message_id = "m-dup",
        .content = "hello",
        .user_openid = "u1",
        .event_id = "e-dup",
        .msg_idx = "idx-dup",
    };
    var first_reply: []u8 = undefined;
    {
        var app = try App.initOffline(std.testing.allocator, io, runtime);
        defer deinitApp(&app);
        try app.handleAndReply(message);
        try std.testing.expectEqual(@as(u32, 1), app.mock_model.calls);
        first_reply = try std.testing.allocator.dupe(u8, app.mock_qq.sends.items[0].content);
    }
    defer std.testing.allocator.free(first_reply);
    var app = try App.initOffline(std.testing.allocator, io, runtime);
    defer deinitApp(&app);
    try app.handleAndReply(message);
    try std.testing.expectEqual(@as(u32, 0), app.mock_model.calls);
    try std.testing.expectEqual(@as(usize, 0), app.mock_qq.sends.items.len);
    try std.testing.expectEqualStrings(first_reply, app.dedup.lookup(&.{"m-dup"}).?.reply);
}

test "crash after intent restores the intent and processes once" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_path = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer std.testing.allocator.free(dir_path);
    const runtime = testRuntime(dir_path);
    const message = ports.InboundMessage{
        .kind = .c2c,
        .message_id = "m-intent",
        .content = "hello",
        .user_openid = "u1",
        .event_id = "e-intent",
    };
    {
        var app = try App.initOffline(std.testing.allocator, io, runtime);
        app.crash_point = .after_intent;
        app.persist_on_deinit = true;
        try std.testing.expectError(error.SimulatedCrash, app.handleAndReply(message));
        try std.testing.expect(app.intents.items.len >= 1);
        deinitApp(&app);
    }
    var app = try App.initOffline(std.testing.allocator, io, runtime);
    defer deinitApp(&app);
    try std.testing.expect(app.intents.items.len >= 1);
    try app.handleAndReply(message);
    try std.testing.expectEqual(@as(u32, 1), app.mock_model.calls);
    try std.testing.expectEqual(@as(usize, 1), app.mock_qq.sends.items.len);
}

test "crash before send retries the same msg_seq" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_path = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer std.testing.allocator.free(dir_path);
    const runtime = testRuntime(dir_path);
    const message = ports.InboundMessage{
        .kind = .c2c,
        .message_id = "m-seq",
        .content = "/help",
        .user_openid = "u1",
        .event_id = "e-seq",
    };
    {
        var app = try App.initOffline(std.testing.allocator, io, runtime);
        app.crash_point = .after_commit_before_send;
        try std.testing.expectError(error.SimulatedCrash, app.handleAndReply(message));
        try std.testing.expectEqual(@as(usize, 1), app.outbox.items.items.len);
        try std.testing.expectEqual(@as(i32, 1), app.outbox.items.items[0].msg_seq);
        deinitApp(&app);
    }
    var app = try App.initOffline(std.testing.allocator, io, runtime);
    defer deinitApp(&app);
    try std.testing.expect(app.mock_qq.sends.items.len >= 1);
    try std.testing.expectEqual(@as(i32, 1), app.mock_qq.sends.items[0].msg_seq);
}

test "crash after send retries the same msg_seq" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_path = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer std.testing.allocator.free(dir_path);
    const runtime = testRuntime(dir_path);
    const message = ports.InboundMessage{
        .kind = .c2c,
        .message_id = "m-ack",
        .content = "/help",
        .user_openid = "u1",
        .event_id = "e-ack",
        .inbound_msg_seq = 4,
    };
    {
        var app = try App.initOffline(std.testing.allocator, io, runtime);
        app.crash_point = .after_send_before_ack;
        try std.testing.expectError(error.SimulatedCrash, app.handleAndReply(message));
        try std.testing.expectEqual(@as(usize, 1), app.mock_qq.sends.items.len);
        try std.testing.expectEqual(@as(i32, 1), app.mock_qq.sends.items[0].msg_seq);
        try std.testing.expectEqual(@as(usize, 1), app.outbox.items.items.len);
        deinitApp(&app);
    }
    var app = try App.initOffline(std.testing.allocator, io, runtime);
    defer deinitApp(&app);
    try std.testing.expect(app.mock_qq.sends.items.len >= 1);
    try std.testing.expectEqual(@as(i32, 1), app.mock_qq.sends.items[0].msg_seq);
    try app.handleAndReply(message);
    try std.testing.expectEqual(@as(usize, 1), app.mock_qq.sends.items.len);
}

test "truncated segmented log still restores committed chat" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_path = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer std.testing.allocator.free(dir_path);
    const runtime = testRuntime(dir_path);
    {
        var app = try App.initOffline(std.testing.allocator, io, runtime);
        defer deinitApp(&app);
        try app.handleAndReply(.{
            .kind = .c2c,
            .message_id = "m-trunc",
            .content = "/help",
            .user_openid = "u1",
            .event_id = "e-trunc",
        });
    }
    const path = try std.fmt.allocPrint(std.testing.allocator, "{s}/seg-0001.log", .{dir_path});
    defer std.testing.allocator.free(path);
    const file = try Io.Dir.cwd().openFile(io, path, .{ .mode = .read_write });
    defer file.close(io);
    const end = try file.length(io);
    try file.writePositionalAll(io, "99|commit|torn", end);
    var app = try App.initOffline(std.testing.allocator, io, runtime);
    defer deinitApp(&app);
    try std.testing.expect(app.dedup.lookup(&.{"m-trunc"}) != null);
}

test "corrupt current snapshot restores previous committed state" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_path = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer std.testing.allocator.free(dir_path);
    const runtime = testRuntime(dir_path);
    {
        var app = try App.initOffline(std.testing.allocator, io, runtime);
        defer deinitApp(&app);
        try app.handleAndReply(.{
            .kind = .c2c,
            .message_id = "m-prev",
            .content = "/help",
            .user_openid = "u1",
            .event_id = "e-prev",
        });
        try app.persistNow();
    }
    const current = try std.fmt.allocPrint(std.testing.allocator, "{s}/snapshot.json", .{dir_path});
    defer std.testing.allocator.free(current);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = current, .data = "corrupt" });
    var app = try App.initOffline(std.testing.allocator, io, runtime);
    defer deinitApp(&app);
    try std.testing.expect(app.dedup.lookup(&.{"m-prev"}) != null);
}

fn groupAppMsg(message_id: []const u8, group: []const u8, member: []const u8, content: []const u8) ports.InboundMessage {
    return .{
        .kind = .group,
        .message_id = message_id,
        .content = content,
        .group_openid = group,
        .member_openid = member,
    };
}

test "restart keeps the committed collection deadline" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_path = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer std.testing.allocator.free(dir_path);
    var runtime = testRuntime(dir_path);
    runtime.action_timeout_ms = 60_000;
    var deadline_ms: i64 = 0;
    {
        var app = try App.initOffline(std.testing.allocator, io, runtime);
        defer deinitApp(&app);
        try app.handleAndReply(groupAppMsg("m-dl-start", "g-dl", "host", "/trpg start lantern"));
        try app.handleAndReply(groupAppMsg("m-dl-begin", "g-dl", "host", "/trpg begin"));
        try app.handleAndReply(groupAppMsg("m-dl-act", "g-dl", "host", "look around"));
        const game = app.games.getByChannel("group:g-dl", null).?;
        deadline_ms = game.deadline_ms;
        try std.testing.expect(deadline_ms > app.clock.clock().nowMs());
        try std.testing.expect(game.phase == .action_collection);
    }
    var app = try App.initOffline(std.testing.allocator, io, runtime);
    defer deinitApp(&app);
    const loaded = app.games.getByChannel("group:g-dl", null).?;
    try std.testing.expectEqual(deadline_ms, loaded.deadline_ms);
    try std.testing.expect(loaded.phase == .action_collection);
}

test "expired window waits for the next inbound message" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_path = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer std.testing.allocator.free(dir_path);
    var runtime = testRuntime(dir_path);
    runtime.action_timeout_ms = expire_timeout_ms;
    {
        var app = try App.initOffline(std.testing.allocator, io, runtime);
        defer deinitApp(&app);
        app.mock_model.reply = "The lantern answers.";
        try app.handleAndReply(groupAppMsg("m-ex-start", "g-ex", "host", "/trpg start lantern"));
        try app.handleAndReply(groupAppMsg("m-ex-begin", "g-ex", "host", "/trpg begin"));
        try app.handleAndReply(groupAppMsg("m-ex-act", "g-ex", "host", "look around"));
        const game = app.games.getByChannel("group:g-ex", null).?;
        try std.testing.expect(game.phase == .action_collection);
    }
    try Io.sleep(io, .fromMilliseconds(expire_wait_ms), .awake);
    var app = try App.initOffline(std.testing.allocator, io, runtime);
    defer deinitApp(&app);
    app.mock_model.reply = "The lantern answers.";
    const loaded = app.games.getByChannel("group:g-ex", null).?;
    try std.testing.expect(loaded.phase == .action_collection);
    try std.testing.expect(app.mock_qq.sends.items.len == 0);
    try std.testing.expect(aggregate.Store.roundDue(loaded, app.clock.clock()));
    try app.handleAndReply(groupAppMsg("m-ex-help", "g-ex", "host", "/help"));
    try std.testing.expect(app.mock_qq.sends.items.len >= 2);
    try std.testing.expectEqualStrings("m-ex-help", app.mock_qq.sends.items[0].message_id);
    try std.testing.expectEqualStrings("m-ex-help", app.mock_qq.sends.items[1].message_id);
    try std.testing.expect(app.mock_qq.sends.items[0].msg_seq != app.mock_qq.sends.items[1].msg_seq);
    try std.testing.expect(std.mem.indexOf(u8, app.mock_qq.sends.items[0].content, "lantern") != null);
    const after = app.games.getByChannel("group:g-ex", null).?;
    try std.testing.expect(after.phase == .action_collection);
    try std.testing.expect(after.deadline_ms > app.clock.clock().nowMs());
}

test "restart resumes a committed round that was not narrated" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_path = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer std.testing.allocator.free(dir_path);
    const runtime = testRuntime(dir_path);
    var recorded_roll: u32 = 0;
    {
        var app = try App.initOffline(std.testing.allocator, io, runtime);
        defer deinitApp(&app);
        app.mock_model.reply = "The lantern answers.";
        try app.handleAndReply(groupAppMsg("m-rs-start", "g-rs", "host", "/trpg start lantern"));
        try app.handleAndReply(groupAppMsg("m-rs-begin", "g-rs", "host", "/trpg begin"));
        app.crash_point = .after_resolve;
        try app.handleAndReply(groupAppMsg("m-rs-act", "g-rs", "host", "look around"));
        const game = app.games.getByChannel("group:g-rs", null).?;
        try std.testing.expect(game.committed);
        try std.testing.expect(game.phase == .narration);
        recorded_roll = game.recorded_roll;
        try std.testing.expect(recorded_roll >= 1);
    }
    var app = try App.initOffline(std.testing.allocator, io, runtime);
    defer deinitApp(&app);
    app.mock_model.reply = "The lantern answers.";
    const loaded = app.games.getByChannel("group:g-rs", null).?;
    try std.testing.expectEqual(recorded_roll, loaded.recorded_roll);
    try std.testing.expect(loaded.phase == .narration);
    try std.testing.expect(app.mock_qq.sends.items.len == 0);
    try app.handleAndReply(groupAppMsg("m-rs-help", "g-rs", "host", "/help"));
    try std.testing.expect(app.mock_qq.sends.items.len >= 2);
    try std.testing.expectEqualStrings("m-rs-help", app.mock_qq.sends.items[0].message_id);
    try std.testing.expectEqualStrings("The lantern answers.", app.mock_qq.sends.items[0].content);
    try std.testing.expect(app.mock_qq.sends.items[0].msg_seq != app.mock_qq.sends.items[1].msg_seq);
    const resumed = app.games.getByChannel("group:g-rs", null).?;
    try std.testing.expect(resumed.phase == .action_collection);
    try std.testing.expect(resumed.deadline_ms > app.clock.clock().nowMs());
}

test "restart skips a paused pending round" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_path = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer std.testing.allocator.free(dir_path);
    const runtime = testRuntime(dir_path);
    var game_key: [16]u8 = undefined;
    var game_key_len: usize = 0;
    {
        var app = try App.initOffline(std.testing.allocator, io, runtime);
        defer deinitApp(&app);
        app.mock_model.reply = "The lantern answers.";
        try app.handleAndReply(groupAppMsg("m-pp-start", "g-pp", "host", "/trpg start lantern"));
        try app.handleAndReply(groupAppMsg("m-pp-begin", "g-pp", "host", "/trpg begin"));
        app.crash_point = .after_resolve;
        try app.handleAndReply(groupAppMsg("m-pp-act", "g-pp", "host", "look around"));
        const game = app.games.getByChannel("group:g-pp", null).?;
        try std.testing.expect(game.committed);
        try std.testing.expect(game.phase == .narration);
        game.paused = true;
        @memcpy(game_key[0..game.key.len], game.key);
        game_key_len = game.key.len;
        try app.persistNow();
    }
    var app = try App.initOffline(std.testing.allocator, io, runtime);
    defer deinitApp(&app);
    const loaded = app.games.get(game_key[0..game_key_len]).?;
    try std.testing.expect(loaded.paused);
    try std.testing.expect(loaded.committed);
    try std.testing.expect(loaded.phase == .narration);
}

test "start pauses the previous game on that channel" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_path = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer std.testing.allocator.free(dir_path);
    const runtime = testRuntime(dir_path);
    var app = try App.initOffline(std.testing.allocator, io, runtime);
    defer deinitApp(&app);
    try app.handleAndReply(groupAppMsg("m-sp-start", "g-sp", "host", "/trpg start lantern"));
    try app.handleAndReply(groupAppMsg("m-sp-begin", "g-sp", "host", "/trpg begin"));
    const first = app.games.getByChannel("group:g-sp", null).?;
    var first_key: [16]u8 = undefined;
    @memcpy(first_key[0..first.key.len], first.key);
    const first_key_len = first.key.len;
    try std.testing.expect(first.phase == .action_collection);
    try app.handleAndReply(groupAppMsg("m-sp-start-b", "g-sp", "host", "/trpg start lantern"));
    const paused = app.games.get(first_key[0..first_key_len]).?;
    try std.testing.expect(paused.paused);
    const active = app.games.getByChannel("group:g-sp", null).?;
    try std.testing.expect(!std.mem.eql(u8, active.key, paused.key));
    try std.testing.expect(active.phase == .lobby);
    try std.testing.expect(!active.paused);
}

test "roll on the app path keeps invalid dice distinct from roster errors" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_path = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer std.testing.allocator.free(dir_path);
    const runtime = testRuntime(dir_path);
    var app = try App.initOffline(std.testing.allocator, io, runtime);
    defer deinitApp(&app);
    try app.handleAndReply(groupAppMsg("m-ar-start", "g-ar", "host", "/trpg start lantern"));
    try app.handleAndReply(groupAppMsg("m-ar-bad", "g-ar", "host", "/roll 1d20xyz"));
    try std.testing.expectEqualStrings("invalid dice", app.mock_qq.sends.items[app.mock_qq.sends.items.len - 1].content);
    const game = app.games.getByChannel("group:g-ar", null).?;
    var long_id: [65]u8 = undefined;
    @memset(&long_id, 'x');
    try game.players.append(app.allocator, .{ .id = try app.allocator.dupe(u8, &long_id) });
    try app.handleAndReply(groupAppMsg("m-ar-roster", "g-ar", "host", "/roll 1d20"));
    const roster_reply = app.mock_qq.sends.items[app.mock_qq.sends.items.len - 1].content;
    try std.testing.expect(!std.mem.eql(u8, roster_reply, "invalid dice"));
    const bad = game.players.pop().?;
    app.allocator.free(bad.id);
}

test "failed timeout is retried on a later message" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_path = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer std.testing.allocator.free(dir_path);
    var runtime = testRuntime(dir_path);
    runtime.action_timeout_ms = expire_timeout_ms;
    var app = try App.initOffline(std.testing.allocator, io, runtime);
    defer deinitApp(&app);
    app.mock_model.reply = "The lantern answers.";
    try app.handleAndReply(groupAppMsg("m-ft-start", "g-ft", "host", "/trpg start lantern"));
    try app.handleAndReply(groupAppMsg("m-ft-begin", "g-ft", "host", "/trpg begin"));
    try app.handleAndReply(groupAppMsg("m-ft-act", "g-ft", "host", "look around"));
    try Io.sleep(io, .fromMilliseconds(expire_wait_ms), .awake);
    app.crash_point = .after_resolve;
    const before = app.mock_qq.sends.items.len;
    try app.handleAndReply(groupAppMsg("m-ft-fail", "g-ft", "host", "/help"));
    const pending = app.games.getByChannel("group:g-ft", null).?;
    try std.testing.expect(pending.committed);
    try std.testing.expect(pending.phase == .narration);
    try std.testing.expect(aggregate.Store.roundDue(pending, app.clock.clock()));
    try std.testing.expect(app.mock_qq.sends.items.len == before + 1);
    app.crash_point = .none;
    try app.handleAndReply(groupAppMsg("m-ft-retry", "g-ft", "host", "/help"));
    try std.testing.expectEqualStrings("m-ft-retry", app.mock_qq.sends.items[before + 1].message_id);
    try std.testing.expectEqualStrings("The lantern answers.", app.mock_qq.sends.items[before + 1].content);
    const resumed = app.games.getByChannel("group:g-ft", null).?;
    try std.testing.expect(resumed.phase == .action_collection);
    try std.testing.expect(!resumed.committed);
}

test "cross-channel switch is rejected" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_path = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer std.testing.allocator.free(dir_path);
    const runtime = testRuntime(dir_path);
    var app = try App.initOffline(std.testing.allocator, io, runtime);
    defer deinitApp(&app);
    try app.handleAndReply(groupAppMsg("m-xa-start", "g-xa", "host", "/trpg start lantern"));
    try app.handleAndReply(groupAppMsg("m-xb-start", "g-xb", "host", "/trpg start lantern"));
    const other = app.games.getByChannel("group:g-xa", null).?;
    var other_key: [16]u8 = undefined;
    @memcpy(other_key[0..other.key.len], other.key);
    const other_key_len = other.key.len;
    const switch_cmd = try std.fmt.allocPrint(app.allocator, "/trpg switch {s}", .{other_key[0..other_key_len]});
    defer app.allocator.free(switch_cmd);
    try app.handleAndReply(groupAppMsg("m-xb-switch", "g-xb", "host", switch_cmd));
    try app.handleAndReply(groupAppMsg("m-xb-confirm", "g-xb", "host", "/trpg confirm"));
    try std.testing.expectEqualStrings("wrong channel", app.mock_qq.sends.items[app.mock_qq.sends.items.len - 1].content);
    const active = app.games.getByChannel("group:g-xb", null).?;
    try std.testing.expect(!std.mem.eql(u8, active.key, other_key[0..other_key_len]));
    try std.testing.expect(!other.paused);
}

test "paused expired collection window stays paused until switched back" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_path = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer std.testing.allocator.free(dir_path);
    var runtime = testRuntime(dir_path);
    runtime.action_timeout_ms = expire_timeout_ms;
    var app = try App.initOffline(std.testing.allocator, io, runtime);
    defer deinitApp(&app);
    app.mock_model.reply = "The lantern answers.";
    try app.handleAndReply(groupAppMsg("m-pz-start", "g-pz", "host", "/trpg start lantern"));
    try app.handleAndReply(groupAppMsg("m-pz-begin", "g-pz", "host", "/trpg begin"));
    const first = app.games.getByChannel("group:g-pz", null).?;
    var first_key: [16]u8 = undefined;
    @memcpy(first_key[0..first.key.len], first.key);
    const first_key_len = first.key.len;
    try app.handleAndReply(groupAppMsg("m-pz-start-b", "g-pz", "host", "/trpg start lantern"));
    const paused = app.games.get(first_key[0..first_key_len]).?;
    try std.testing.expect(paused.paused);
    try std.testing.expect(paused.phase == .action_collection);
    try Io.sleep(io, .fromMilliseconds(expire_wait_ms), .awake);
    try app.handleAndReply(groupAppMsg("m-pz-help", "g-pz", "host", "/help"));
    try std.testing.expect(paused.paused);
    try std.testing.expect(paused.phase == .action_collection);
    try app.handleAndReply(groupAppMsg("m-pz-switch", "g-pz", "host", "/trpg switch game-1"));
    try app.handleAndReply(groupAppMsg("m-pz-confirm", "g-pz", "host", "/trpg confirm"));
    const resumed = app.games.get(first_key[0..first_key_len]).?;
    try std.testing.expect(!resumed.paused);
    try std.testing.expect(resumed.phase == .action_collection);
    const before = app.mock_qq.sends.items.len;
    try app.handleAndReply(groupAppMsg("m-pz-resume", "g-pz", "host", "/help"));
    try std.testing.expect(app.mock_qq.sends.items.len >= before + 2);
    try std.testing.expectEqualStrings("m-pz-resume", app.mock_qq.sends.items[before].message_id);
    try std.testing.expect(resumed.deadline_ms > app.clock.clock().nowMs());
}

test "interval 400 sends narration then the command reply" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_path = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer std.testing.allocator.free(dir_path);
    var runtime = testRuntime(dir_path);
    runtime.action_timeout_ms = expire_timeout_ms;
    runtime.outbox_min_interval_ms = 400;
    var app = try App.initOffline(std.testing.allocator, io, runtime);
    defer deinitApp(&app);
    app.mock_model.reply = "The lantern answers.";
    try app.handleAndReply(groupAppMsg("m-iv-start", "g-iv", "host", "/trpg start lantern"));
    try app.handleAndReply(groupAppMsg("m-iv-begin", "g-iv", "host", "/trpg begin"));
    try app.handleAndReply(groupAppMsg("m-iv-act", "g-iv", "host", "look around"));
    try std.testing.expect(app.outbox.items.items.len == 0);
    try Io.sleep(io, .fromMilliseconds(expire_wait_ms), .awake);
    const game = app.games.getByChannel("group:g-iv", null).?;
    try std.testing.expect(aggregate.Store.roundDue(game, app.clock.clock()));
    const before = app.mock_qq.sends.items.len;
    try app.handleAndReply(groupAppMsg("m-iv-help", "g-iv", "host", "/help"));
    try std.testing.expect(app.mock_qq.sends.items.len >= before + 2);
    try std.testing.expectEqualStrings("m-iv-help", app.mock_qq.sends.items[before].message_id);
    try std.testing.expectEqualStrings("m-iv-help", app.mock_qq.sends.items[before + 1].message_id);
    try std.testing.expectEqualStrings("The lantern answers.", app.mock_qq.sends.items[before].content);
    try std.testing.expect(app.mock_qq.sends.items[before].msg_seq != app.mock_qq.sends.items[before + 1].msg_seq);
    try std.testing.expect(app.outbox.items.items.len == 0);
}

test "mock qq rejects a message id that was never received" {
    var mock = MockQq.init(std.testing.allocator);
    defer mock.deinit();
    try std.testing.expectError(error.InvalidPayload, mock.qq().reply(.{
        .kind = .group,
        .group_openid = "g-mock",
        .message_id = "timeout",
    }, "nope", 1));
}

test "rejected send is not marked acked" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_path = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer std.testing.allocator.free(dir_path);
    var app = try App.initOffline(std.testing.allocator, io, testRuntime(dir_path));
    defer deinitApp(&app);
    app.mock_qq.reject_code = 40011003;
    app.mock_qq.reject_left = 1;
    try std.testing.expectError(error.SendFailed, app.handleAndReply(.{
        .kind = .c2c,
        .message_id = "m-rej",
        .content = "/help",
        .user_openid = "u-rej",
        .event_id = "e-rej",
    }));
    try std.testing.expectEqual(@as(usize, 0), app.mock_qq.sends.items.len);
    try std.testing.expectEqual(@as(usize, 1), app.outbox.items.items.len);
    try std.testing.expect(!app.dedup.lookup(&.{"m-rej"}).?.acked);
    try std.testing.expect(!app.dedup.lookup(&.{"m-rej"}).?.dropped);
}

test "duplicate send code acks the same msg_id and msg_seq" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_path = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer std.testing.allocator.free(dir_path);
    var app = try App.initOffline(std.testing.allocator, io, testRuntime(dir_path));
    defer deinitApp(&app);
    app.mock_qq.reject_code = 40054005;
    app.mock_qq.reject_left = 1;
    try app.handleAndReply(.{
        .kind = .c2c,
        .message_id = "m-dup-ack",
        .content = "/help",
        .user_openid = "u-dup-ack",
        .event_id = "e-dup-ack",
    });
    try std.testing.expectEqual(@as(usize, 1), app.mock_qq.attempts.items.len);
    try std.testing.expectEqual(@as(i32, 1), app.mock_qq.attempts.items[0].msg_seq);
    try std.testing.expectEqual(@as(usize, 0), app.mock_qq.sends.items.len);
    try std.testing.expectEqual(@as(usize, 0), app.outbox.items.items.len);
    try std.testing.expect(app.dedup.lookup(&.{"m-dup-ack"}).?.acked);
}

test "retry-later send reuses the same pair then acks" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_path = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer std.testing.allocator.free(dir_path);
    var app = try App.initOffline(std.testing.allocator, io, testRuntime(dir_path));
    defer deinitApp(&app);
    app.mock_qq.reject_code = 40054006;
    app.mock_qq.reject_left = 1;
    try app.handleAndReply(.{
        .kind = .c2c,
        .message_id = "m-retry",
        .content = "/help",
        .user_openid = "u-retry",
        .event_id = "e-retry",
    });
    try std.testing.expectEqual(@as(usize, 2), app.mock_qq.attempts.items.len);
    try std.testing.expectEqual(app.mock_qq.attempts.items[0].msg_seq, app.mock_qq.attempts.items[1].msg_seq);
    try std.testing.expectEqualStrings("m-retry", app.mock_qq.attempts.items[0].message_id);
    try std.testing.expectEqualStrings("m-retry", app.mock_qq.attempts.items[1].message_id);
    try std.testing.expectEqual(@as(usize, 1), app.mock_qq.sends.items.len);
    try std.testing.expect(app.dedup.lookup(&.{"m-retry"}).?.acked);
}

test "retry-later send stops after the bounded attempts" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_path = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer std.testing.allocator.free(dir_path);
    const runtime = testRuntime(dir_path);
    {
        var app = try App.initOffline(std.testing.allocator, io, runtime);
        defer deinitApp(&app);
        app.mock_qq.reject_code = 50055002;
        app.mock_qq.reject_left = 8;
        try std.testing.expectError(error.SendFailed, app.handleAndReply(.{
            .kind = .c2c,
            .message_id = "m-bound",
            .content = "/help",
            .user_openid = "u-bound",
            .event_id = "e-bound",
        }));
        try std.testing.expectEqual(@as(usize, 3), app.mock_qq.attempts.items.len);
        try std.testing.expectEqual(@as(usize, 1), app.outbox.items.items.len);
        try std.testing.expectEqual(@as(u32, 3), app.outbox.items.items[0].retries);
        try std.testing.expect(!app.dedup.lookup(&.{"m-bound"}).?.acked);
        try std.testing.expectEqual(@as(i32, 1), app.outbox.items.items[0].msg_seq);
    }
    var restored = try App.initOffline(std.testing.allocator, io, runtime);
    defer deinitApp(&restored);
    try std.testing.expectEqual(@as(usize, 1), restored.outbox.items.items.len);
    try std.testing.expectEqual(@as(u32, 3), restored.outbox.items.items[0].retries);
    try std.testing.expect(!restored.dedup.lookup(&.{"m-bound"}).?.acked);
}

test "permanent send rejection is logged and removed without retry" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_path = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer std.testing.allocator.free(dir_path);
    const runtime = testRuntime(dir_path);
    observe.startCapture(std.testing.allocator);
    defer observe.stopCapture();
    {
        var app = try App.initOffline(std.testing.allocator, io, runtime);
        defer deinitApp(&app);
        app.mock_qq.reject_code = 40054004;
        app.mock_qq.reject_left = 4;
        try app.handleAndReply(.{
            .kind = .c2c,
            .message_id = "m-drop",
            .content = "/help",
            .user_openid = "u-drop",
            .event_id = "e-drop",
        });
        try std.testing.expectEqual(@as(usize, 1), app.mock_qq.attempts.items.len);
        try std.testing.expectEqual(@as(usize, 0), app.mock_qq.sends.items.len);
        try std.testing.expectEqual(@as(usize, 0), app.outbox.items.items.len);
        try std.testing.expect(!app.dedup.lookup(&.{"m-drop"}).?.acked);
        try std.testing.expect(app.dedup.lookup(&.{"m-drop"}).?.dropped);
        try std.testing.expect(std.mem.indexOf(u8, observe.captured(), "\"err_code\":40054004") != null);
        try app.handleAndReply(.{
            .kind = .c2c,
            .message_id = "m-drop",
            .content = "/help",
            .user_openid = "u-drop",
            .event_id = "e-drop",
        });
        try std.testing.expectEqual(@as(usize, 1), app.mock_qq.attempts.items.len);
    }
    var restored = try App.initOffline(std.testing.allocator, io, runtime);
    defer deinitApp(&restored);
    try restored.handleAndReply(.{
        .kind = .c2c,
        .message_id = "m-drop",
        .content = "/help",
        .user_openid = "u-drop",
        .event_id = "e-drop",
    });
    try std.testing.expectEqual(@as(usize, 0), restored.mock_qq.attempts.items.len);
    try std.testing.expect(restored.dedup.lookup(&.{"m-drop"}).?.dropped);
}

test "classify send outcomes for the Issue 14 codes" {
    try std.testing.expect(classifySend(.{ .sent = true }) == .ack);
    try std.testing.expect(classifySend(.{ .sent = false, .err_code = 40054005 }) == .ack);
    try std.testing.expect(classifySend(.{ .sent = false, .err_code = 40054006 }) == .retry_later);
    try std.testing.expect(classifySend(.{ .sent = false, .err_code = 40034004 }) == .retry_later);
    try std.testing.expect(classifySend(.{ .sent = false, .err_code = 50055001 }) == .retry_later);
    try std.testing.expect(classifySend(.{ .sent = false, .err_code = 50055002 }) == .retry_later);
    try std.testing.expect(classifySend(.{ .sent = false, .err_code = 50055006 }) == .retry_later);
    try std.testing.expect(classifySend(.{ .sent = false, .err_code = 40054004 }) == .drop);
    try std.testing.expect(classifySend(.{ .sent = false, .err_code = 40034005 }) == .drop);
    try std.testing.expect(classifySend(.{ .sent = false, .err_code = 40034128 }) == .drop);
    try std.testing.expect(classifySend(.{ .sent = false, .err_code = 40054002 }) == .drop);
    try std.testing.expect(classifySend(.{ .sent = false, .err_code = 40054008 }) == .drop);
    try std.testing.expect(classifySend(.{ .sent = false, .err_code = 40034145 }) == .drop);
    try std.testing.expect(classifySend(.{ .sent = false, .err_code = 40034006 }) == .drop);
    try std.testing.expect(classifySend(.{ .sent = false, .err_code = 40054017 }) == .drop);
    try std.testing.expect(classifySend(.{ .sent = false, .err_code = 40011003 }) == .hold);
}

test "journal deliberation without a tab fails restore" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_path = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer std.testing.allocator.free(dir_path);
    const runtime = testRuntime(dir_path);
    {
        var app = try App.initOffline(std.testing.allocator, io, runtime);
        defer deinitApp(&app);
        try app.handleAndReply(.{
            .kind = .c2c,
            .message_id = "m-delib",
            .content = "/help",
            .user_openid = "u1",
            .event_id = "e-delib",
        });
    }
    var log = try log_mod.Log.open(std.testing.allocator, io, dir_path, runtime.log_segment_records);
    defer log.deinit();
    _ = try log.append("deliberation", "missing-tab");
    try std.testing.expectError(error.CorruptLog, App.initOffline(std.testing.allocator, io, runtime));
}

test "commit without an event id fails restore" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_path = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer std.testing.allocator.free(dir_path);
    const runtime = testRuntime(dir_path);
    {
        var app = try App.initOffline(std.testing.allocator, io, runtime);
        defer deinitApp(&app);
        try app.handleAndReply(.{
            .kind = .c2c,
            .message_id = "m-commit",
            .content = "/help",
            .user_openid = "u1",
            .event_id = "e-commit",
        });
    }
    var log = try log_mod.Log.open(std.testing.allocator, io, dir_path, runtime.log_segment_records);
    defer log.deinit();
    _ = try log.append("commit", "\tm-commit\t\t\treply");
    try std.testing.expectError(error.CorruptLog, App.initOffline(std.testing.allocator, io, runtime));
}

test "gateway send failure keeps the transport running" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_path = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer std.testing.allocator.free(dir_path);
    const runtime = productionRuntime(dir_path);
    var app = try App.initOffline(std.testing.allocator, io, runtime);
    defer deinitApp(&app);
    var parsed = try qq_api.parseEvent(std.testing.allocator, qq_api.fixtures.c2c_message_create);
    defer parsed.deinit();
    app.mock_qq.fail_sends = 1;
    App.onGatewayEvent(&app, &parsed);
    try std.testing.expect(app.handler_error == null);
    try std.testing.expectEqual(@as(usize, 0), app.mock_qq.sends.items.len);
    try std.testing.expect(app.outbox.items.items.len >= 1);
    try std.testing.expect(!app.dedup.lookup(&.{"ROBOT1.0_c2c"}).?.acked);
    try app.handleAndReply(.{
        .kind = .c2c,
        .message_id = "m-gw-next",
        .content = "/help",
        .user_openid = "USEROPENID",
        .event_id = "e-gw-next",
    });
    try std.testing.expect(app.mock_qq.sends.items.len >= 2);
    try std.testing.expectEqualStrings("ROBOT1.0_c2c", app.mock_qq.sends.items[0].message_id);
    try std.testing.expectEqualStrings("m-gw-next", app.mock_qq.sends.items[1].message_id);
    try std.testing.expect(app.handler_error == null);
}

test "webhook send failure keeps the transport running" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_path = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer std.testing.allocator.free(dir_path);
    const runtime = productionRuntime(dir_path);
    var app = try App.initOffline(std.testing.allocator, io, runtime);
    defer deinitApp(&app);
    var parsed = try qq_api.parseEvent(std.testing.allocator, qq_api.fixtures.c2c_message_create);
    defer parsed.deinit();
    app.mock_qq.fail_sends = 1;
    try std.testing.expect(App.onWebhookEvent(&app, &parsed));
    try std.testing.expect(app.handler_error == null);
    try std.testing.expectEqual(@as(usize, 0), app.mock_qq.sends.items.len);
    try std.testing.expect(!app.dedup.lookup(&.{"ROBOT1.0_c2c"}).?.acked);
}

test "persist failure stops the inbound handler" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_path = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer std.testing.allocator.free(dir_path);
    const runtime = productionRuntime(dir_path);
    const blocker = try std.fmt.allocPrint(std.testing.allocator, "{s}/not-a-dir", .{dir_path});
    defer std.testing.allocator.free(blocker);
    var app = try App.initOffline(std.testing.allocator, io, runtime);
    defer deinitApp(&app);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = blocker, .data = "x" });
    app.runtime.data_dir = blocker;
    app.persist_on_deinit = false;
    var parsed = try qq_api.parseEvent(std.testing.allocator, qq_api.fixtures.c2c_message_create);
    defer parsed.deinit();
    App.onGatewayEvent(&app, &parsed);
    try std.testing.expect(app.handler_error != null);
    try std.testing.expect(app.persist_failed);
}

test "drain sends a leftover reply before the next one" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_path = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer std.testing.allocator.free(dir_path);
    const runtime = productionRuntime(dir_path);
    var app = try App.initOffline(std.testing.allocator, io, runtime);
    defer deinitApp(&app);
    app.mock_qq.fail_sends = 1;
    try std.testing.expectError(error.SendFailed, app.handleAndReply(.{
        .kind = .c2c,
        .message_id = "m-left-a",
        .content = "/help",
        .user_openid = "u-left",
        .event_id = "e-left-a",
    }));
    try std.testing.expectEqual(@as(usize, 1), app.outbox.items.items.len);
    try std.testing.expect(!app.dedup.lookup(&.{"m-left-a"}).?.acked);
    try app.handleAndReply(.{
        .kind = .c2c,
        .message_id = "m-left-b",
        .content = "/help",
        .user_openid = "u-left",
        .event_id = "e-left-b",
    });
    try std.testing.expectEqual(@as(usize, 2), app.mock_qq.sends.items.len);
    try std.testing.expectEqualStrings("m-left-a", app.mock_qq.sends.items[0].message_id);
    try std.testing.expectEqualStrings("m-left-b", app.mock_qq.sends.items[1].message_id);
    try std.testing.expect(app.dedup.lookup(&.{"m-left-a"}).?.acked);
    try std.testing.expect(app.dedup.lookup(&.{"m-left-b"}).?.acked);
    try std.testing.expectEqual(@as(usize, 0), app.outbox.items.items.len);
}

test "invalid route opens no session and settles nothing" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_path = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer std.testing.allocator.free(dir_path);
    var runtime = productionRuntime(dir_path);
    runtime.action_timeout_ms = expire_timeout_ms;
    var app = try App.initOffline(std.testing.allocator, io, runtime);
    defer deinitApp(&app);
    app.mock_model.reply = "The lantern answers.";
    try app.handleAndReply(groupAppMsg("m-ir-start", "g-ir", "host", "/trpg start lantern"));
    try app.handleAndReply(groupAppMsg("m-ir-begin", "g-ir", "host", "/trpg begin"));
    try app.handleAndReply(groupAppMsg("m-ir-act", "g-ir", "host", "look around"));
    try Io.sleep(io, .fromMilliseconds(expire_wait_ms), .awake);
    const due = app.games.getByChannel("group:g-ir", null).?;
    try std.testing.expect(aggregate.Store.roundDue(due, app.clock.clock()));
    const before = app.mock_qq.sends.items.len;
    try app.handleAndReply(.{
        .kind = .group,
        .message_id = "m-ir-bad",
        .content = "/help",
        .group_openid = "g-ir",
        .member_openid = "",
        .event_id = "e-ir-bad",
    });
    try std.testing.expect(aggregate.Store.roundDue(due, app.clock.clock()));
    try std.testing.expectEqualStrings("unsupported", app.mock_qq.sends.items[app.mock_qq.sends.items.len - 1].content);
    try std.testing.expect(app.mock_qq.sends.items.len == before + 1);
    try app.handleAndReply(.{
        .kind = .group,
        .message_id = "m-ir-new",
        .content = "/help",
        .group_openid = "g-ir-new",
        .member_openid = "",
        .event_id = "e-ir-new",
    });
    try std.testing.expect(!app.sessions.sessions.contains("group:g-ir-new"));
    try app.handleAndReply(groupAppMsg("m-ir-help", "g-ir", "host", "/help"));
    try std.testing.expect(app.mock_qq.sends.items.len >= before + 4);
    try std.testing.expectEqualStrings("The lantern answers.", app.mock_qq.sends.items[before + 2].content);
}

test "timeout send failure is not rewritten as internal" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_path = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer std.testing.allocator.free(dir_path);
    var runtime = productionRuntime(dir_path);
    runtime.action_timeout_ms = expire_timeout_ms;
    var app = try App.initOffline(std.testing.allocator, io, runtime);
    defer deinitApp(&app);
    app.mock_model.reply = "The lantern answers.";
    try app.handleAndReply(groupAppMsg("m-ts-start", "g-ts", "host", "/trpg start lantern"));
    try app.handleAndReply(groupAppMsg("m-ts-begin", "g-ts", "host", "/trpg begin"));
    try app.handleAndReply(groupAppMsg("m-ts-act", "g-ts", "host", "look around"));
    try Io.sleep(io, .fromMilliseconds(expire_wait_ms), .awake);
    const before = app.mock_qq.sends.items.len;
    app.mock_qq.fail_sends = 1;
    try std.testing.expectError(error.SendFailed, app.handleAndReply(groupAppMsg("m-ts-help", "g-ts", "host", "/help")));
    try std.testing.expectEqual(before, app.mock_qq.sends.items.len);
    for (app.mock_qq.sends.items) |send| {
        try std.testing.expect(!std.mem.eql(u8, send.content, "internal"));
    }
    try std.testing.expect(app.outbox.items.items.len >= 1);
    try app.handleAndReply(groupAppMsg("m-ts-retry", "g-ts", "host", "/help"));
    try std.testing.expect(app.mock_qq.sends.items.len >= before + 2);
    try std.testing.expectEqualStrings("The lantern answers.", app.mock_qq.sends.items[before].content);
}

test "snapshot timers section fails restore" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_path = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer std.testing.allocator.free(dir_path);
    const runtime = productionRuntime(dir_path);
    {
        var app = try App.initOffline(std.testing.allocator, io, runtime);
        defer deinitApp(&app);
        try app.handleAndReply(.{
            .kind = .c2c,
            .message_id = "m-tm",
            .content = "/help",
            .user_openid = "u-tm",
            .event_id = "e-tm",
        });
    }
    const current = try std.fmt.allocPrint(std.testing.allocator, "{s}/snapshot.json", .{dir_path});
    defer std.testing.allocator.free(current);
    const previous = try std.fmt.allocPrint(std.testing.allocator, "{s}/snapshot.prev", .{dir_path});
    defer std.testing.allocator.free(previous);
    const bytes = try Io.Dir.cwd().readFileAlloc(io, current, std.testing.allocator, .limited(4 * 1024 * 1024));
    defer std.testing.allocator.free(bytes);
    const at = std.mem.indexOf(u8, bytes, "[intents ") orelse return error.TestUnexpectedResult;
    const with_timers = try std.fmt.allocPrint(std.testing.allocator, "{s}[timers 0]\n\n{s}", .{ bytes[0..at], bytes[at..] });
    defer std.testing.allocator.free(with_timers);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = current, .data = with_timers });
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = previous, .data = with_timers });
    try std.testing.expectError(error.CorruptSnapshot, App.initOffline(std.testing.allocator, io, runtime));
}

test "app resumes pending narration at interval 400" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_path = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer std.testing.allocator.free(dir_path);
    const runtime = productionRuntime(dir_path);
    {
        var app = try App.initOffline(std.testing.allocator, io, runtime);
        defer deinitApp(&app);
        app.mock_model.reply = "The lantern answers.";
        try app.handleAndReply(groupAppMsg("m-pn-start", "g-pn", "host", "/trpg start lantern"));
        try app.handleAndReply(groupAppMsg("m-pn-begin", "g-pn", "host", "/trpg begin"));
        app.crash_point = .after_resolve;
        try app.handleAndReply(groupAppMsg("m-pn-act", "g-pn", "host", "look around"));
        const game = app.games.getByChannel("group:g-pn", null).?;
        try std.testing.expect(game.committed);
        try std.testing.expect(game.phase == .narration);
    }
    var app = try App.initOffline(std.testing.allocator, io, runtime);
    defer deinitApp(&app);
    app.mock_model.reply = "The lantern answers.";
    try std.testing.expect(app.mock_qq.sends.items.len == 0);
    try app.handleAndReply(groupAppMsg("m-pn-help", "g-pn", "host", "/help"));
    try std.testing.expect(app.mock_qq.sends.items.len >= 2);
    try std.testing.expectEqualStrings("The lantern answers.", app.mock_qq.sends.items[0].content);
    try std.testing.expectEqualStrings("m-pn-help", app.mock_qq.sends.items[0].message_id);
    try std.testing.expectEqualStrings("m-pn-help", app.mock_qq.sends.items[1].message_id);
    const resumed = app.games.getByChannel("group:g-pn", null).?;
    try std.testing.expect(resumed.phase == .action_collection);
    try std.testing.expect(resumed.deadline_ms > app.clock.clock().nowMs());
}

fn testGateway(io: Io) live.Gateway {
    return .{
        .allocator = std.testing.allocator,
        .io = io,
        .http = undefined,
        .tokens = undefined,
        .api_base = "http://127.0.0.1",
        .options = .{},
    };
}

fn attachTestGateway(app: *App, gateway: *live.Gateway, session_id: []const u8) !void {
    gateway.session_id = try std.testing.allocator.dupe(u8, session_id);
    app.gateway = gateway;
}

test "durable commit publishes the resume watermark" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_path = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer std.testing.allocator.free(dir_path);
    const runtime = testRuntime(dir_path);
    var app = try App.initOffline(std.testing.allocator, io, runtime);
    defer deinitApp(&app);
    var gateway = testGateway(io);
    defer gateway.deinit();
    try attachTestGateway(&app, &gateway, "sess-wm");
    defer app.gateway = null;
    try app.handleAndReply(.{
        .kind = .c2c,
        .message_id = "m-wm",
        .content = "/help",
        .user_openid = "u-wm",
        .event_id = "e-wm",
        .sequence = 7,
    });
    try std.testing.expectEqual(@as(?i64, 7), app.committed_seq);
    try std.testing.expectEqual(@as(?i64, 7), gateway.committed_seq);
    try std.testing.expectEqualStrings("sess-wm", app.gateway_session);
}

test "restart restores the committed resume watermark" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_path = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer std.testing.allocator.free(dir_path);
    const runtime = testRuntime(dir_path);
    {
        var app = try App.initOffline(std.testing.allocator, io, runtime);
        defer deinitApp(&app);
        var gateway = testGateway(io);
        defer gateway.deinit();
        try attachTestGateway(&app, &gateway, "sess-rs");
        defer app.gateway = null;
        try app.handleAndReply(.{
            .kind = .c2c,
            .message_id = "m-rs-wm",
            .content = "/help",
            .user_openid = "u-rs-wm",
            .event_id = "e-rs-wm",
            .sequence = 11,
        });
    }
    var app = try App.initOffline(std.testing.allocator, io, runtime);
    defer deinitApp(&app);
    try std.testing.expectEqual(@as(?i64, 11), app.committed_seq);
    try std.testing.expectEqualStrings("sess-rs", app.gateway_session);
    var gateway = live.Gateway{
        .allocator = std.testing.allocator,
        .io = io,
        .http = undefined,
        .tokens = undefined,
        .api_base = "http://127.0.0.1",
        .options = .{},
    };
    defer gateway.deinit();
    gateway.session_id = try std.testing.allocator.dupe(u8, app.gateway_session);
    gateway.last_seq = app.committed_seq;
    if (app.committed_seq) |seq| gateway.commitSeq(seq);
    try std.testing.expectEqual(@as(?i64, 11), gateway.committed_seq);
    try std.testing.expect(gateway.session_id != null);
}

test "watermark stays put until the dispatch is durable" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_path = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer std.testing.allocator.free(dir_path);
    const runtime = testRuntime(dir_path);
    {
        var app = try App.initOffline(std.testing.allocator, io, runtime);
        var gateway = testGateway(io);
        try attachTestGateway(&app, &gateway, "sess-hold");
        app.crash_point = .after_intent;
        try std.testing.expectError(error.SimulatedCrash, app.handleAndReply(.{
            .kind = .c2c,
            .message_id = "m-hold",
            .content = "/help",
            .user_openid = "u-hold",
            .event_id = "e-hold",
            .sequence = 5,
        }));
        try std.testing.expect(app.committed_seq == null);
        try std.testing.expect(gateway.committed_seq == null);
        app.gateway = null;
        gateway.deinit();
        deinitApp(&app);
    }
    var app = try App.initOffline(std.testing.allocator, io, runtime);
    defer deinitApp(&app);
    try std.testing.expect(app.committed_seq == null);
}

test "persist failure does not advance the resume watermark" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_path = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer std.testing.allocator.free(dir_path);
    const runtime = testRuntime(dir_path);
    const blocker = try std.fmt.allocPrint(std.testing.allocator, "{s}/not-a-dir", .{dir_path});
    defer std.testing.allocator.free(blocker);
    var app = try App.initOffline(std.testing.allocator, io, runtime);
    defer deinitApp(&app);
    var gateway = testGateway(io);
    defer gateway.deinit();
    try attachTestGateway(&app, &gateway, "sess-pf");
    defer app.gateway = null;
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = blocker, .data = "x" });
    app.runtime.data_dir = blocker;
    app.persist_on_deinit = false;
    try std.testing.expectError(error.NotDir, app.handleAndReply(.{
        .kind = .c2c,
        .message_id = "m-pf-wm",
        .content = "/help",
        .user_openid = "u-pf-wm",
        .event_id = "e-pf-wm",
        .sequence = 8,
    }));
    try std.testing.expect(app.committed_seq == null);
    try std.testing.expect(gateway.committed_seq == null);
    try std.testing.expect(app.persist_failed);
}

test "gateway handler publishes the fixture dispatch sequence" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_path = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer std.testing.allocator.free(dir_path);
    const runtime = testRuntime(dir_path);
    var app = try App.initOffline(std.testing.allocator, io, runtime);
    defer deinitApp(&app);
    var gateway = testGateway(io);
    defer gateway.deinit();
    try attachTestGateway(&app, &gateway, "sess-fix");
    defer app.gateway = null;
    var parsed = try qq_api.parseEvent(std.testing.allocator, qq_api.fixtures.c2c_message_create);
    defer parsed.deinit();
    App.onGatewayEvent(&app, &parsed);
    try std.testing.expect(app.handler_error == null);
    try std.testing.expectEqual(@as(?i64, 2), app.committed_seq);
    try std.testing.expectEqual(@as(?i64, 2), gateway.committed_seq);
}

test "deinit persists a final snapshot" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_path = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer std.testing.allocator.free(dir_path);
    const runtime = testRuntime(dir_path);
    {
        var app = try App.initOffline(std.testing.allocator, io, runtime);
        try app.handleAndReply(.{
            .kind = .c2c,
            .message_id = "m-deinit-snap",
            .content = "/help",
            .user_openid = "u-deinit-snap",
            .event_id = "e-deinit-snap",
        });
        try app.deinit();
    }
    const loaded = (try persist.loadValid(io, std.testing.allocator, dir_path)).?;
    defer std.testing.allocator.free(loaded.bytes);
    try std.testing.expect(loaded.snapshot.dedup.len > 0);
}

test "deinit reports a failed final snapshot" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_path = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer std.testing.allocator.free(dir_path);
    const runtime = testRuntime(dir_path);
    const blocker = try std.fmt.allocPrint(std.testing.allocator, "{s}/not-a-dir", .{dir_path});
    defer std.testing.allocator.free(blocker);
    var app = try App.initOffline(std.testing.allocator, io, runtime);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = blocker, .data = "x" });
    app.runtime.data_dir = blocker;
    try std.testing.expectError(error.NotDir, app.deinit());
}

fn testEnviron() std.process.Environ {
    const Holder = struct {
        var entries: [1:null]?[*:0]const u8 = .{undefined};
        const line: [:0]const u8 = "DEEPSEEK_API_KEY=test-model-token";
    };
    Holder.entries[0] = Holder.line.ptr;
    return .{ .block = .{ .slice = &Holder.entries } };
}

const SignalRunner = struct {
    app: *App,
    err: ?anyerror = null,
    done: std.atomic.Value(bool) = .init(false),

    fn run(self: *SignalRunner) void {
        self.app.run() catch |err| {
            self.err = err;
        };
        self.done.store(true, .release);
    }
};

fn waitDone(io: Io, flag: *std.atomic.Value(bool)) !void {
    var spins: usize = 0;
    while (!flag.load(.acquire)) {
        if (spins > 400) return error.Timeout;
        try Io.sleep(io, .fromMilliseconds(10), .awake);
        spins += 1;
    }
}

test "SIGTERM stops the webhook runtime and persists a final snapshot" {
    var threaded: std.Io.Threaded = .init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_path = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer std.testing.allocator.free(dir_path);
    var runtime = testRuntime(dir_path);
    runtime.transport = .webhook;
    runtime.webhook_bind = "127.0.0.1";
    runtime.webhook_port = 0;
    runtime.qq_api_base = "http://127.0.0.1";
    runtime.deepseek_base_url = "http://127.0.0.1";
    var app = try App.init(std.testing.allocator, io, testEnviron(), runtime, .{
        .app_id = "test",
        .app_secret = "test",
        .deepseek_api_key = "test",
    });
    var runner = SignalRunner{ .app = &app };
    const thread = try std.Thread.spawn(.{}, SignalRunner.run, .{&runner});
    var spins: usize = 0;
    while (!app.transport_live.load(.acquire)) {
        if (spins > 400) return error.Timeout;
        try Io.sleep(io, .fromMilliseconds(10), .awake);
        spins += 1;
    }
    try std.posix.raise(.TERM);
    try waitDone(io, &runner.done);
    thread.join();
    if (runner.err) |err| {
        app.persist_on_deinit = false;
        try app.deinit();
        return err;
    }
    try app.deinit();
    const loaded = (try persist.loadValid(io, std.testing.allocator, dir_path)).?;
    defer std.testing.allocator.free(loaded.bytes);
}

test "signal path reports a failed final snapshot" {
    var threaded: std.Io.Threaded = .init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_path = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer std.testing.allocator.free(dir_path);
    const blocker = try std.fmt.allocPrint(std.testing.allocator, "{s}/not-a-dir", .{dir_path});
    defer std.testing.allocator.free(blocker);
    var runtime = testRuntime(dir_path);
    runtime.transport = .webhook;
    runtime.webhook_bind = "127.0.0.1";
    runtime.webhook_port = 0;
    runtime.qq_api_base = "http://127.0.0.1";
    runtime.deepseek_base_url = "http://127.0.0.1";
    var app = try App.init(std.testing.allocator, io, testEnviron(), runtime, .{
        .app_id = "test",
        .app_secret = "test",
        .deepseek_api_key = "test",
    });
    var runner = SignalRunner{ .app = &app };
    const thread = try std.Thread.spawn(.{}, SignalRunner.run, .{&runner});
    var spins: usize = 0;
    while (!app.transport_live.load(.acquire)) {
        if (spins > 400) return error.Timeout;
        try Io.sleep(io, .fromMilliseconds(10), .awake);
        spins += 1;
    }
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = blocker, .data = "x" });
    app.runtime.data_dir = blocker;
    try std.posix.raise(.TERM);
    try waitDone(io, &runner.done);
    thread.join();
    try std.testing.expect(runner.err != null);
    app.persist_on_deinit = false;
    try app.deinit();
}

fn dataFileExists(io: Io, dir_path: []const u8, name: []const u8) !bool {
    const path = try std.fmt.allocPrint(std.testing.allocator, "{s}/{s}", .{ dir_path, name });
    defer std.testing.allocator.free(path);
    const file = Io.Dir.cwd().openFile(io, path, .{}) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => |e| return e,
    };
    file.close(io);
    return true;
}

fn compactRuntime(data_dir: []const u8) config.Runtime {
    var runtime = testRuntime(data_dir);
    runtime.log_segment_records = 2;
    return runtime;
}

test "durable snapshot removes sealed log segments and recovery still works" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_path = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer std.testing.allocator.free(dir_path);
    const runtime = compactRuntime(dir_path);
    const first = ports.InboundMessage{
        .kind = .c2c,
        .message_id = "m-compact-1",
        .content = "/help",
        .user_openid = "u-compact",
        .event_id = "e-compact-1",
    };
    {
        var app = try App.initOffline(std.testing.allocator, io, runtime);
        defer deinitApp(&app);
        try app.handleAndReply(first);
        try app.handleAndReply(.{
            .kind = .c2c,
            .message_id = "m-compact-2",
            .content = "/help",
            .user_openid = "u-compact",
            .event_id = "e-compact-2",
        });
        try app.handleAndReply(.{
            .kind = .c2c,
            .message_id = "m-compact-3",
            .content = "/help",
            .user_openid = "u-compact",
            .event_id = "e-compact-3",
        });
        try app.handleAndReply(.{
            .kind = .c2c,
            .message_id = "m-compact-4",
            .content = "/help",
            .user_openid = "u-compact",
            .event_id = "e-compact-4",
        });
    }
    try std.testing.expect(!try dataFileExists(io, dir_path, "seg-0001.log"));
    var app = try App.initOffline(std.testing.allocator, io, runtime);
    defer deinitApp(&app);
    try std.testing.expect(app.dedup.lookup(&.{"m-compact-1"}) != null);
    try std.testing.expect(app.dedup.lookup(&.{"m-compact-4"}) != null);
    const sends_before = app.mock_qq.sends.items.len;
    try app.handleAndReply(first);
    try std.testing.expectEqual(sends_before, app.mock_qq.sends.items.len);
}

test "corrupt current snapshot still restores after sealed segments are removed" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_path = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer std.testing.allocator.free(dir_path);
    const runtime = compactRuntime(dir_path);
    {
        var app = try App.initOffline(std.testing.allocator, io, runtime);
        defer deinitApp(&app);
        try app.handleAndReply(.{
            .kind = .c2c,
            .message_id = "m-compact-prev-1",
            .content = "/help",
            .user_openid = "u-compact-prev",
            .event_id = "e-compact-prev-1",
        });
        try app.handleAndReply(.{
            .kind = .c2c,
            .message_id = "m-compact-prev-2",
            .content = "/help",
            .user_openid = "u-compact-prev",
            .event_id = "e-compact-prev-2",
        });
        try app.handleAndReply(.{
            .kind = .c2c,
            .message_id = "m-compact-prev-3",
            .content = "/help",
            .user_openid = "u-compact-prev",
            .event_id = "e-compact-prev-3",
        });
        try app.handleAndReply(.{
            .kind = .c2c,
            .message_id = "m-compact-prev-4",
            .content = "/help",
            .user_openid = "u-compact-prev",
            .event_id = "e-compact-prev-4",
        });
    }
    try std.testing.expect(!try dataFileExists(io, dir_path, "seg-0001.log"));
    const current = try std.fmt.allocPrint(std.testing.allocator, "{s}/snapshot.json", .{dir_path});
    defer std.testing.allocator.free(current);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = current, .data = "corrupt" });
    var app = try App.initOffline(std.testing.allocator, io, runtime);
    defer deinitApp(&app);
    try std.testing.expect(app.dedup.lookup(&.{"m-compact-prev-1"}) != null);
    try std.testing.expect(app.dedup.lookup(&.{"m-compact-prev-4"}) != null);
}

test "durable snapshot bounds journal.log" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_path = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer std.testing.allocator.free(dir_path);
    const runtime = testRuntime(dir_path);
    {
        var app = try App.initOffline(std.testing.allocator, io, runtime);
        defer deinitApp(&app);
        try app.handleAndReply(.{
            .kind = .c2c,
            .message_id = "m-journal-bound",
            .content = "/help",
            .user_openid = "u-journal-bound",
            .event_id = "e-journal-bound",
        });
    }
    const path = try std.fmt.allocPrint(std.testing.allocator, "{s}/journal.log", .{dir_path});
    defer std.testing.allocator.free(path);
    const bytes = try Io.Dir.cwd().readFileAlloc(io, path, std.testing.allocator, .limited(1024));
    defer std.testing.allocator.free(bytes);
    try std.testing.expectEqual(@as(usize, 0), bytes.len);
}

test "inbound operational logs omit message bodies by default" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_path = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer std.testing.allocator.free(dir_path);
    var runtime = testRuntime(dir_path);
    runtime.log_message_bodies = false;
    var app = try App.initOffline(std.testing.allocator, io, runtime);
    defer deinitApp(&app);
    observe.startCapture(std.testing.allocator);
    defer observe.stopCapture();
    try app.handleAndReply(.{
        .kind = .c2c,
        .message_id = "m-log-body-off",
        .content = "unique-inbound-body-off",
        .user_openid = "u-log-body-off",
        .event_id = "e-log-body-off",
    });
    try std.testing.expect(std.mem.indexOf(u8, observe.captured(), "unique-inbound-body-off") == null);
    try std.testing.expect(std.mem.indexOf(u8, observe.captured(), "\"message_id\":\"m-log-body-off\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, observe.captured(), "\"event\":\"inbound\"") != null);
}

test "inbound operational logs include message bodies when enabled" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_path = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer std.testing.allocator.free(dir_path);
    var runtime = testRuntime(dir_path);
    runtime.log_message_bodies = true;
    var app = try App.initOffline(std.testing.allocator, io, runtime);
    defer deinitApp(&app);
    observe.startCapture(std.testing.allocator);
    defer observe.stopCapture();
    try app.handleAndReply(.{
        .kind = .c2c,
        .message_id = "m-log-body-on",
        .content = "unique-inbound-body-on",
        .user_openid = "u-log-body-on",
        .event_id = "e-log-body-on",
    });
    try std.testing.expect(std.mem.indexOf(u8, observe.captured(), "\"content\":\"unique-inbound-body-on\"") != null);
}

test "operational logs never include bound secrets" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_path = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer std.testing.allocator.free(dir_path);
    var runtime = testRuntime(dir_path);
    runtime.log_message_bodies = true;
    var app = try App.initOffline(std.testing.allocator, io, runtime);
    defer deinitApp(&app);
    var secret_buf: [32]u8 = undefined;
    var key_buf: [32]u8 = undefined;
    const secret = try std.fmt.bufPrint(&secret_buf, "{s}{s}", .{ "super-", "secret-value" });
    const api_key = try std.fmt.bufPrint(&key_buf, "{s}{s}", .{ "deepseek-", "secret-key" });
    app.secrets.app_secret = secret;
    app.secrets.deepseek_api_key = api_key;
    app.bindObserve();
    observe.startCapture(std.testing.allocator);
    defer observe.stopCapture();
    try app.handleAndReply(.{
        .kind = .c2c,
        .message_id = "m-log-secret",
        .content = "token super-secret-value deepseek-secret-key",
        .user_openid = "u-log-secret",
        .event_id = "e-log-secret",
    });
    try observe.logError("reply failed", error.SendFailed);
    try std.testing.expect(std.mem.indexOf(u8, observe.captured(), "super-secret-value") == null);
    try std.testing.expect(std.mem.indexOf(u8, observe.captured(), "deepseek-secret-key") == null);
    try std.testing.expect(std.mem.indexOf(u8, observe.captured(), observe.redacted_label) != null);
}
