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
const qq_api = @import("qq_api");
const events = @import("runtime/events.zig");
const dedup_mod = @import("runtime/dedup.zig");
const outbox_mod = @import("runtime/outbox.zig");
const persist = @import("runtime/persist.zig");
const clock_mod = @import("runtime/clock.zig");
const timers_mod = @import("runtime/timers.zig");
const actor_mod = @import("runtime/actor.zig");
const log_mod = @import("runtime/log.zig");
const deliberation_mod = @import("runtime/deliberation.zig");
const tool_tree = @import("trpg/tool_tree.zig");

pub const App = struct {
    allocator: Allocator,
    io: Io,
    runtime: config.Runtime,
    secrets: config.Secrets,
    sessions: session_mod.SessionStore,
    games: aggregate.Store,
    content: live.ContentAdapter = .{},
    model: live.ModelAdapter,
    trpg_mock: trpg.Mock = .{},
    qq_session: *qq_api.Session,
    qq_adapter: live.QqAdapter = undefined,
    ctx: router.Context = undefined,
    dedup: dedup_mod.Store,
    outbox: outbox_mod.Outbox,
    clock: clock_mod.RealClock,
    timers: timers_mod.Scheduler,
    mailbox: actor_mod.Mailbox,
    pending: std.StringHashMap(router.PendingNav),
    event_log: log_mod.Log,
    intents: std.ArrayList([]u8) = .empty,
    gateway: ?*qq_api.Gateway = null,
    committed_seq: ?i64 = null,
    gateway_session: []u8 = &.{},
    chat_commits: u32 = 0,
    deliberation: deliberation_mod.Store,
    model_calls: u32 = 0,
    tools: tool_tree.Store,

    pub fn init(
        allocator: Allocator,
        io: Io,
        environ: std.process.Environ,
        runtime: config.Runtime,
        secrets: config.Secrets,
    ) !App {
        const qq_session = try qq_api.Session.create(allocator, io, .{
            .app_id = secrets.app_id,
            .client_secret = secrets.app_secret,
        }, runtime.qq_api_base);
        errdefer qq_session.destroy();

        var app = App{
            .allocator = allocator,
            .io = io,
            .runtime = runtime,
            .secrets = secrets,
            .sessions = session_mod.SessionStore.init(allocator, runtime.max_session_turns),
            .games = aggregate.Store.init(allocator, runtime.prng_seed, runtime.action_timeout_ms, runtime.action_char_limit),
            .model = try live.ModelAdapter.init(allocator, io, environ, runtime),
            .qq_session = qq_session,
            .dedup = dedup_mod.Store.init(allocator),
            .outbox = outbox_mod.Outbox.init(allocator, runtime.outbox_max_chars, runtime.outbox_min_interval_ms),
            .clock = .{ .io = io },
            .timers = timers_mod.Scheduler.init(allocator),
            .mailbox = actor_mod.Mailbox.init(allocator),
            .pending = std.StringHashMap(router.PendingNav).init(allocator),
            .event_log = try log_mod.Log.open(allocator, io, runtime.data_dir, runtime.log_segment_records),
            .deliberation = deliberation_mod.Store.init(allocator),
            .tools = tool_tree.Store.init(allocator),
        };
        errdefer app.model.deinit();
        app.bind();
        app.restore() catch {};
        return app;
    }

    pub fn deinit(self: *App) void {
        self.persistNow() catch {};
        self.model.deinit();
        self.sessions.deinit();
        self.games.deinit();
        self.dedup.deinit();
        self.outbox.deinit();
        self.timers.deinit();
        self.mailbox.deinit();
        self.pending.deinit();
        self.event_log.deinit();
        self.deliberation.deinit();
        self.tools.deinit();
        for (self.intents.items) |intent| self.allocator.free(intent);
        self.intents.deinit(self.allocator);
        if (self.gateway_session.len > 0) self.allocator.free(self.gateway_session);
        self.qq_session.destroy();
        self.* = undefined;
    }

    fn bind(self: *App) void {
        self.qq_adapter = .{ .session = self.qq_session };
        self.ctx = .{
            .allocator = self.allocator,
            .bot_name = self.runtime.bot_name,
            .content = self.content.content(),
            .model = self.model.model(),
            .engines = self.trpg_mock.engines(),
            .sessions = &self.sessions,
            .games = &self.games,
            .clock = self.clock.clock(),
            .timers = &self.timers,
            .pending = &self.pending,
            .log_message_bodies = self.runtime.log_message_bodies,
            .persist_delete = self.runtime.persist_delete,
            .deliberation = &self.deliberation,
            .event_log = &self.event_log,
            .model_calls = &self.model_calls,
            .tools = &self.tools,
        };
    }

    pub fn run(self: *App) !void {
        switch (self.runtime.transport) {
            .websocket => try self.runWebsocket(),
            .webhook => try self.runWebhook(),
        }
    }

    fn runWebsocket(self: *App) !void {
        var gateway = qq_api.Gateway{
            .allocator = self.allocator,
            .io = self.io,
            .http = &self.qq_session.http,
            .tokens = &self.qq_session.tokens,
            .api_base = self.runtime.qq_api_base,
            .options = .{
                .intents = self.runtime.intents,
                .shard = .{ self.runtime.shard_id, self.runtime.shard_count },
                .handler = onGatewayEvent,
                .handler_ctx = self,
            },
        };
        defer gateway.deinit();
        self.gateway = &gateway;
        defer self.gateway = null;
        if (self.gateway_session.len > 0) {
            gateway.session_id = try self.allocator.dupe(u8, self.gateway_session);
            gateway.last_seq = self.committed_seq;
        }
        try gateway.run();
    }

    fn runWebhook(self: *App) !void {
        var server = try qq_api.webhook.Server.listen(self.allocator, self.io, .{
            .secret = self.secrets.app_secret,
            .app_id = self.secrets.app_id,
            .handler = onWebhookEvent,
            .handler_ctx = self,
        }, self.runtime.webhook_bind, self.runtime.webhook_port);
        defer server.stop();
        server.serve();
    }

    fn onGatewayEvent(ctx: ?*anyopaque, parsed: *qq_api.ParsedEvent) void {
        const self: *App = @ptrCast(@alignCast(ctx.?));
        const message = live.inboundFromEvent(parsed) orelse return;
        self.handleAndReply(message) catch {
            logErr(self.io, "reply failed");
        };
    }

    fn onWebhookEvent(ctx: ?*anyopaque, parsed: *qq_api.ParsedEvent) bool {
        const self: *App = @ptrCast(@alignCast(ctx.?));
        const message = live.inboundFromEvent(parsed) orelse return true;
        self.handleAndReply(message) catch {
            logErr(self.io, "reply failed");
            return false;
        };
        return true;
    }

    pub fn handleAndReply(self: *App, message: ports.InboundMessage) !void {
        const event = events.fromMessage(message);
        if (self.dedup.lookup(&event.keys)) |outcome| {
            if (!outcome.acked) try self.sendStored(message, outcome.reply, outcome.msg_seq);
            return;
        }

        const actor_key = try actor_mod.keyFromMessage(self.allocator, message);
        defer self.allocator.free(actor_key);
        if (!try self.mailbox.tryEnter(actor_key)) return;
        defer self.mailbox.leave(actor_key);

        try self.recordIntent("model", message.message_id);
        try self.persistNow();
        const reply = router.handle(&self.ctx, message) catch {
            const fallback = try self.content.content().render(self.allocator, .copy_internal_error, "", self.runtime.bot_name);
            defer self.allocator.free(fallback);
            try self.commitAndSend(message, event.keys, fallback);
            return;
        };
        defer self.allocator.free(reply);
        try self.commitAndSend(message, event.keys, reply);
        try self.drainTimers();
        if (message.sequence) |seq| self.committed_seq = seq;
        if (self.gateway) |gateway| {
            if (gateway.session_id) |sid| {
                if (self.gateway_session.len > 0) self.allocator.free(self.gateway_session);
                self.gateway_session = try self.allocator.dupe(u8, sid);
            }
        }
        try self.persistNow();
        logErr(self.io, "handled event");
    }

    fn commitAndSend(self: *App, message: ports.InboundMessage, keys: [3][]const u8, reply: []const u8) !void {
        try self.dedup.record(&keys, reply);
        try self.recordIntent("qq", message.message_id);
        _ = try self.event_log.append("commit", message.message_id);
        try self.outbox.enqueue(.{
            .kind = message.kind,
            .user_openid = message.user_openid,
            .group_openid = message.group_openid,
            .message_id = message.message_id,
        }, reply);
        if (self.outbox.items.items.len > 0) {
            self.dedup.setSeq(&keys, self.outbox.items.items[0].msg_seq);
        }
        self.chat_commits += 1;
        try self.persistNow();
        try self.drainOutbox();
        self.dedup.markAcked(&keys);
        try self.persistNow();
    }

    fn drainTimers(self: *App) !void {
        while (self.timers.due(self.clock.clock().nowMs())) |timer| {
            _ = timer;
        }
    }

    fn drainOutbox(self: *App) !void {
        while (self.outbox.items.items.len > 0) {
            const now = self.clock.clock().nowMs();
            if (!self.outbox.ready(now)) break;
            const item = self.outbox.pop().?;
            defer outbox_mod.freeItem(self.allocator, item);
            try self.qq_adapter.qq().reply(item.target, item.content, item.msg_seq);
            self.outbox.markSent(now);
        }
    }

    fn sendStored(self: *App, message: ports.InboundMessage, content: []const u8, msg_seq: i32) !void {
        try self.qq_adapter.qq().reply(.{
            .kind = message.kind,
            .user_openid = message.user_openid,
            .group_openid = message.group_openid,
            .message_id = message.message_id,
        }, content, msg_seq);
    }

    fn send(self: *App, message: ports.InboundMessage, content: []const u8) !void {
        try self.sendStored(message, content, 1);
    }

    fn recordIntent(self: *App, kind: []const u8, key: []const u8) !void {
        const line = try std.fmt.allocPrint(self.allocator, "{s}:{s}", .{ kind, key });
        try self.intents.append(self.allocator, line);
        _ = try self.event_log.append("intent", line);
    }

    fn persistNow(self: *App) !void {
        const sessions = try self.sessions.encode(self.allocator);
        defer self.allocator.free(sessions);
        const history = try self.sessions.encodeHistory(self.allocator);
        defer self.allocator.free(history);
        const dedup = try self.dedup.encode(self.allocator);
        defer self.allocator.free(dedup);
        const deliberation = try self.deliberation.encode(self.allocator);
        defer self.allocator.free(deliberation);
        const tools = try self.tools.encode(self.allocator);
        defer self.allocator.free(tools);
        const bytes = try persist.encodeSnapshot(self.allocator, .{
            .prng_seed = self.runtime.prng_seed,
            .dedup = dedup,
            .sessions = sessions,
            .history = history,
            .gateway_session = self.gateway_session,
            .gateway_seq = self.committed_seq orelse 0,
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
    }

    fn restore(self: *App) !void {
        if (try persist.load(self.io, self.allocator, self.runtime.data_dir)) |loaded| {
            defer self.allocator.free(loaded);
            try self.sessions.load(loaded);
        }
        const Replay = struct {
            store: *deliberation_mod.Store,
            fn visit(replay: *@This(), payload: []const u8) !void {
                const first = std.mem.indexOfScalar(u8, payload, '\t') orelse return;
                const rest = payload[first + 1 ..];
                if (std.mem.indexOfScalar(u8, rest, '\t')) |second| {
                    const kind = std.meta.stringToEnum(deliberation_mod.Kind, rest[0..second]) orelse .narration_plan;
                    try replay.store.recordKind(payload[0..first], kind, rest[second + 1 ..]);
                } else {
                    try replay.store.record(payload[0..first], rest);
                }
            }
        };
        var replay = Replay{ .store = &self.deliberation };
        try self.event_log.replay(self.allocator, "deliberation", &replay);
    }
};

fn logErr(io: Io, message: []const u8) void {
    var buf: [256]u8 = undefined;
    var writer = Io.File.Writer.init(.stderr(), io, &buf);
    writer.interface.print("{s}\n", .{message}) catch {};
    writer.interface.flush() catch {};
}
