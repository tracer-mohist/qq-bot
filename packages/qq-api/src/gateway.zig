//! QQ Bot WebSocket gateway transport.
//!
//! Primary event path: GET /gateway, Identify, Heartbeat, Resume.
//! Webhook remains a separate optional transport in webhook.zig.

const std = @import("std");
const builtin = @import("builtin");
const token = @import("token.zig");
const event = @import("event.zig");

const log = std.log.scoped(.qq_api_gateway);

pub const intent_group_and_c2c: u32 = 1 << 25;
pub const default_shard = [2]u32{ 0, 1 };
pub const dispatch_queue_capacity: usize = 32;

pub const Handler = *const fn (ctx: ?*anyopaque, parsed: *event.ParsedEvent) void;
pub const SkipHandler = *const fn (ctx: ?*anyopaque, seq: i64) anyerror!void;

pub const Hello = struct {
    heartbeat_interval: u32,
};

pub const Ready = struct {
    session_id: []const u8,
};

pub const Options = struct {
    intents: u32 = intent_group_and_c2c,
    shard: [2]u32 = default_shard,
    handler: ?Handler = null,
    skip_handler: ?SkipHandler = null,
    handler_ctx: ?*anyopaque = null,
    reconnect_backoff_ms: u32 = 1000,
    /// Minimum spacing between GET /gateway attempts. The wait before the next
    /// fetch is max(reconnect backoff, this interval minus elapsed time since the
    /// last attempt). Tests may set 0.
    gateway_fetch_min_interval_ms: u32 = default_gateway_fetch_min_interval_ms,
};

/// Documented GET /gateway limit is 2 queries per minute.
pub const gateway_fetch_per_minute: u32 = 2;
/// Minimum spacing above 30s so back-to-back attempts cannot fetch at t=0, t=30s, and t=60s.
/// 32s matches the default capped reconnect delay. There is no second limiter.
pub const default_gateway_fetch_min_interval_ms: u32 = 32_000;

/// Exponential reconnect delay from the configured base, capped at 32 times that base.
pub fn reconnectDelayMs(base_ms: u32, attempt: u32) u32 {
    if (base_ms == 0) return 0;
    const shift: u5 = @intCast(@min(attempt, 5));
    const delay = @as(u64, base_ms) << shift;
    return @intCast(@min(delay, std.math.maxInt(u32)));
}

/// Close 4008 waits twice the capped reconnect delay, which is longer than any normal backoff.
pub fn rateLimitDelayMs(base_ms: u32) u32 {
    const cap = reconnectDelayMs(base_ms, 5);
    const delay = @as(u64, cap) * 2;
    return @intCast(@min(delay, std.math.maxInt(u32)));
}

/// Remaining wait so the next GET /gateway attempt stays at least min_interval_ms after the last one.
pub fn remainingFetchIntervalMs(min_interval_ms: u32, elapsed_ms: u64) u32 {
    if (min_interval_ms == 0 or elapsed_ms >= min_interval_ms) return 0;
    return min_interval_ms - @as(u32, @intCast(elapsed_ms));
}

/// Reconnect delay before the next GET /gateway: max(backoff, remaining fetch interval).
pub fn pacedReconnectDelayMs(base_ms: u32, attempt: u32, min_interval_ms: u32, elapsed_ms: u64) u32 {
    return @max(reconnectDelayMs(base_ms, attempt), remainingFetchIntervalMs(min_interval_ms, elapsed_ms));
}

/// Close 4008 delay: twice the capped backoff, and never shorter than the remaining fetch interval.
pub fn pacedRateLimitDelayMs(base_ms: u32, min_interval_ms: u32, elapsed_ms: u64) u32 {
    const remaining = remainingFetchIntervalMs(min_interval_ms, elapsed_ms);
    const paced_cap = @max(reconnectDelayMs(base_ms, 5), remaining);
    const doubled = @as(u64, paced_cap) * 2;
    const delay = @max(@max(doubled, rateLimitDelayMs(base_ms)), remaining);
    return @intCast(@min(delay, std.math.maxInt(u32)));
}

pub const CloseAction = enum {
    resume_session,
    identify,
    resume_or_identify,
    stop,
    fatal,
};

pub fn parseCloseCode(payload: []const u8) u16 {
    if (payload.len < 2) return 1005;
    return std.mem.readInt(u16, payload[0..2], .big);
}

pub fn classifyClose(code: u16) CloseAction {
    return switch (code) {
        4009 => .resume_session,
        4008 => .resume_or_identify,
        4006, 4007 => .identify,
        4900...4913 => .identify,
        4914, 4915 => .stop,
        4001, 4002, 4010...4014 => .fatal,
        else => .resume_or_identify,
    };
}

pub const Gateway = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    http: *std.http.Client,
    tokens: *token.Manager,
    api_base: []const u8,
    options: Options,
    session_id: ?[]u8 = null,
    last_seq: ?i64 = null,
    committed_seq: ?i64 = null,
    last_close_code: ?u16 = null,
    rate_limit_wait: bool = false,
    heartbeat_interval_ms: u32 = 45000,
    heartbeat_acked: std.atomic.Value(bool) = .init(true),
    reconnect_attempt: u32 = 0,
    last_gateway_fetch: ?std.Io.Clock.Timestamp = null,
    last_backoff_ms: std.atomic.Value(u32) = .init(0),
    max_backoff_ms: std.atomic.Value(u32) = .init(0),
    stop_flag: std.atomic.Value(bool) = .init(false),
    shutdown_error: ?anyerror = null,
    write_mutex: std.Io.Mutex = .init,
    socket_mutex: std.Io.Mutex = .init,
    seq_mutex: std.Io.Mutex = .init,
    socket: ?*Socket = null,
    dispatch_queue: ?*DispatchQueue = null,
    dispatch_queue_high_water: std.atomic.Value(usize) = .init(0),

    /// Caller supplies the last committed dispatch `s` after durable commit.
    pub fn commitSeq(self: *Gateway, seq: i64) void {
        self.committed_seq = seq;
    }

    fn clearSession(self: *Gateway) void {
        if (self.session_id) |id| self.allocator.free(id);
        self.session_id = null;
        self.setLastSeq(null);
        self.committed_seq = null;
    }

    fn setLastSeq(self: *Gateway, seq: ?i64) void {
        self.seq_mutex.lockUncancelable(self.io);
        defer self.seq_mutex.unlock(self.io);
        self.last_seq = seq;
    }

    fn currentLastSeq(self: *Gateway) ?i64 {
        self.seq_mutex.lockUncancelable(self.io);
        defer self.seq_mutex.unlock(self.io);
        return self.last_seq;
    }

    fn noteDispatchQueueLen(self: *Gateway, len: usize) void {
        var previous = self.dispatch_queue_high_water.load(.monotonic);
        while (len > previous) {
            previous = self.dispatch_queue_high_water.cmpxchgWeak(previous, len, .monotonic, .monotonic) orelse break;
        }
    }

    fn applyClose(self: *Gateway, code: u16) !void {
        self.last_close_code = code;
        self.rate_limit_wait = code == 4008;
        switch (classifyClose(code)) {
            .resume_session, .resume_or_identify => {},
            .identify => self.clearSession(),
            .stop => return error.GatewayStopped,
            .fatal => return error.GatewayFatal,
        }
    }

    pub fn deinit(self: *Gateway) void {
        self.stop();
        if (self.session_id) |id| self.allocator.free(id);
        self.session_id = null;
    }

    pub fn stop(self: *Gateway) void {
        self.stop_flag.store(true, .release);
        self.socket_mutex.lockUncancelable(self.io);
        defer self.socket_mutex.unlock(self.io);
        if (self.socket) |sock| {
            sock.shutdown() catch |err| {
                self.shutdown_error = err;
            };
        }
    }

    pub fn run(self: *Gateway) !void {
        while (!self.stop_flag.load(.acquire)) {
            self.runOnce() catch |err| {
                log.warn("gateway session ended: {s}", .{@errorName(err)});
                if (self.shutdown_error) |shutdown_err| return shutdown_err;
                if (self.stop_flag.load(.acquire)) return;
                switch (err) {
                    error.GatewayStopped, error.GatewayFatal => return err,
                    else => {},
                }
                try self.sleepReconnectBackoff();
                continue;
            };
            if (self.shutdown_error) |shutdown_err| return shutdown_err;
            return;
        }
        if (self.shutdown_error) |shutdown_err| return shutdown_err;
    }

    fn noteGatewayFetchAttempt(self: *Gateway) void {
        self.last_gateway_fetch = std.Io.Clock.Timestamp.now(self.io, .awake);
    }

    fn elapsedSinceLastGatewayFetchMs(self: *const Gateway) u64 {
        const last = self.last_gateway_fetch orelse return std.math.maxInt(u64);
        const elapsed_ms = last.untilNow(self.io).raw.toMilliseconds();
        if (elapsed_ms <= 0) return 0;
        return @intCast(elapsed_ms);
    }

    fn sleepReconnectBackoff(self: *Gateway) !void {
        const elapsed_ms = self.elapsedSinceLastGatewayFetchMs();
        const delay = if (self.rate_limit_wait)
            pacedRateLimitDelayMs(
                self.options.reconnect_backoff_ms,
                self.options.gateway_fetch_min_interval_ms,
                elapsed_ms,
            )
        else
            pacedReconnectDelayMs(
                self.options.reconnect_backoff_ms,
                self.reconnect_attempt,
                self.options.gateway_fetch_min_interval_ms,
                elapsed_ms,
            );
        self.rate_limit_wait = false;
        self.last_backoff_ms.store(delay, .release);
        const previous_max = self.max_backoff_ms.load(.acquire);
        if (delay > previous_max) self.max_backoff_ms.store(delay, .release);
        self.reconnect_attempt += 1;
        if (delay == 0) return;
        var remaining = delay;
        while (remaining > 0) {
            if (self.stop_flag.load(.acquire)) return;
            const slice = @min(remaining, 50);
            try self.io.sleep(.fromMilliseconds(slice), .awake);
            remaining -= slice;
        }
    }

    fn markHealthySession(self: *Gateway) void {
        self.reconnect_attempt = 0;
    }

    fn publishSocket(self: *Gateway, sock: *Socket) void {
        self.socket_mutex.lockUncancelable(self.io);
        defer self.socket_mutex.unlock(self.io);
        self.socket = sock;
        if (self.stop_flag.load(.acquire)) {
            sock.shutdown() catch |err| {
                self.shutdown_error = err;
            };
        }
    }

    fn releaseSocket(self: *Gateway, sock: *Socket) void {
        self.socket_mutex.lockUncancelable(self.io);
        sock.close();
        self.socket = null;
        self.socket_mutex.unlock(self.io);
        self.allocator.destroy(sock);
    }

    fn runOnce(self: *Gateway) !void {
        self.noteGatewayFetchAttempt();
        const url = try fetchGatewayUrl(self.allocator, self.http, self.tokens, self.api_base);
        defer self.allocator.free(url);
        log.info("connecting gateway", .{});

        const sock = try Socket.connect(self.allocator, self.io, url);
        self.publishSocket(sock);
        defer self.releaseSocket(sock);

        const hello_text = try self.readGatewayText(sock);
        defer self.allocator.free(hello_text);
        const hello = try parseHello(self.allocator, hello_text);
        self.heartbeat_interval_ms = hello.heartbeat_interval;
        self.heartbeat_acked.store(true, .release);

        const access = try self.tokens.get();
        if (self.session_id) |sid| {
            if (self.committed_seq) |seq| {
                const resume_payload = try encodeResume(self.allocator, access, sid, seq);
                defer self.allocator.free(resume_payload);
                try self.writeText(sock, resume_payload);
            } else {
                const identify = try encodeIdentify(self.allocator, access, self.options.intents, self.options.shard);
                defer self.allocator.free(identify);
                try self.writeText(sock, identify);
            }
        } else {
            const identify = try encodeIdentify(self.allocator, access, self.options.intents, self.options.shard);
            defer self.allocator.free(identify);
            try self.writeText(sock, identify);
        }

        var dispatch_queue = DispatchQueue{ .gateway = self, .socket = sock };
        try dispatch_queue.start();
        self.dispatch_queue = &dispatch_queue;
        defer {
            dispatch_queue.stopAndJoin();
            self.dispatch_queue = null;
        }

        var hb_state = HeartbeatState{ .gateway = self, .socket = sock };
        const hb_thread = try std.Thread.spawn(.{}, heartbeatLoop, .{&hb_state});
        var heartbeat_joined = false;
        defer {
            if (!heartbeat_joined) {
                hb_state.stop.store(true, .release);
                hb_thread.join();
            }
        }

        const session_result = self.readSession(sock);
        hb_state.stop.store(true, .release);
        hb_thread.join();
        heartbeat_joined = true;
        dispatch_queue.stopAndJoin();
        if (dispatch_queue.failure) |err| return err;
        if (hb_state.failure) |err| return err;
        try session_result;
    }

    fn readSession(self: *Gateway, sock: *Socket) !void {
        while (!self.stop_flag.load(.acquire)) {
            const text = try self.readGatewayText(sock);
            defer self.allocator.free(text);
            try self.handlePayload(sock, text);
        }
    }

    fn readGatewayText(self: *Gateway, sock: *Socket) ![]u8 {
        return sock.readText(self.allocator) catch |err| switch (err) {
            error.ConnectionClose => {
                try self.applyClose(sock.close_code);
                return error.Disconnected;
            },
            error.EndOfStream => return error.Disconnected,
            else => |e| return e,
        };
    }

    fn writeText(self: *Gateway, sock: *Socket, text: []const u8) !void {
        try self.write_mutex.lock(self.io);
        defer self.write_mutex.unlock(self.io);
        try sock.writeText(self.io, text);
    }

    fn handlePayload(self: *Gateway, sock: ?*Socket, bytes: []const u8) !void {
        var parsed = try event.parsePayload(self.allocator, bytes);
        defer parsed.deinit();
        if (parsed.payload.s) |seq| self.setLastSeq(seq);

        const op: event.Opcode = @fromBackingInt(@intCast(parsed.payload.op));
        switch (op) {
            .heartbeat_ack => self.heartbeat_acked.store(true, .release),
            .heartbeat => {
                const beat = try encodeHeartbeat(self.allocator, self.currentLastSeq());
                defer self.allocator.free(beat);
                const socket = sock orelse return error.MissingSocket;
                self.heartbeat_acked.store(false, .release);
                try self.writeText(socket, beat);
            },
            .reconnect => return error.ReconnectRequested,
            .invalid_session => {
                // Official pages do not document opcode 9 `d`. Drop the session and Identify.
                self.clearSession();
                return error.InvalidSession;
            },
            .dispatch => try self.handleDispatchOrEnqueue(bytes, parsed),
            else => log.info("ignored gateway opcode {d}", .{parsed.payload.op}),
        }
    }

    fn handleDispatchOrEnqueue(self: *Gateway, raw: []const u8, parsed: event.ParsedPayload) !void {
        if (self.dispatch_queue) |queue| {
            const type_name = parsed.payload.t orelse {
                try queue.enqueue(raw);
                return;
            };
            if (std.mem.eql(u8, type_name, "READY") or std.mem.eql(u8, type_name, "RESUMED")) {
                try self.handleDispatch(raw, parsed);
                return;
            }
            try queue.enqueue(raw);
            return;
        }
        try self.handleDispatch(raw, parsed);
    }

    fn handleDispatch(self: *Gateway, raw: []const u8, parsed: event.ParsedPayload) !void {
        const type_name = parsed.payload.t orelse {
            try self.skipUndecodableDispatch(parsed, null, error.MissingEventType);
            return;
        };
        if (std.mem.eql(u8, type_name, "READY")) {
            const ready = try std.json.parseFromValueLeaky(Ready, parsed.arena.allocator(), parsed.payload.d, .{
                .ignore_unknown_fields = true,
            });
            const next_session = try self.allocator.dupe(u8, ready.session_id);
            if (self.session_id) |id| self.allocator.free(id);
            self.session_id = next_session;
            self.committed_seq = null;
            self.markHealthySession();
            log.info("gateway ready", .{});
            return;
        }
        if (std.mem.eql(u8, type_name, "RESUMED")) {
            self.markHealthySession();
            log.info("gateway resumed", .{});
            return;
        }

        var parsed_event = event.parseEvent(self.allocator, raw) catch |err| {
            try self.skipUndecodableDispatch(parsed, type_name, err);
            return;
        };
        defer parsed_event.deinit();
        log.info("dispatch event {s}", .{type_name});
        if (self.options.handler) |handler| handler(self.options.handler_ctx, &parsed_event);
    }

    fn handleQueuedDispatch(self: *Gateway, raw: []const u8) !void {
        var parsed = try event.parsePayload(self.allocator, raw);
        defer parsed.deinit();
        try self.handleDispatch(raw, parsed);
    }

    fn skipUndecodableDispatch(self: *Gateway, parsed: event.ParsedPayload, type_name: ?[]const u8, err: anyerror) !void {
        // Zig's test runner fails a test that emits error logs, so unit and
        // e2e coverage records the same fields at warn. The live runtime logs
        // this per-event failure at error.
        if (builtin.is_test) {
            log.warn("undecodable dispatch t={s} s={?} id={s}: {s}", .{
                type_name orelse "",
                parsed.payload.s,
                parsed.payload.id orelse "",
                @errorName(err),
            });
        } else {
            log.err("undecodable dispatch t={s} s={?} id={s}: {s}", .{
                type_name orelse "",
                parsed.payload.s,
                parsed.payload.id orelse "",
                @errorName(err),
            });
        }
        const seq = parsed.payload.s orelse return;
        if (self.options.skip_handler) |skip| {
            try skip(self.options.handler_ctx, seq);
            return;
        }
        self.commitSeq(seq);
    }
};

const HeartbeatState = struct {
    gateway: *Gateway,
    socket: *Socket,
    stop: std.atomic.Value(bool) = .init(false),
    failure: ?anyerror = null,
};

fn heartbeatStopped(state: *const HeartbeatState) bool {
    return state.stop.load(.acquire) or state.gateway.stop_flag.load(.acquire);
}

fn heartbeatLoop(state: *HeartbeatState) void {
    heartbeatLoopOnce(state) catch |err| {
        if (heartbeatStopped(state)) return;
        state.failure = err;
        state.socket.shutdown() catch |shutdown_err| {
            log.warn("heartbeat shutdown failed: {s}", .{@errorName(shutdown_err)});
        };
    };
}

fn heartbeatLoopOnce(state: *HeartbeatState) !void {
    const interval_ms: i64 = @intCast(state.gateway.heartbeat_interval_ms);
    while (!heartbeatStopped(state)) {
        var remaining = interval_ms;
        while (remaining > 0) {
            if (heartbeatStopped(state)) return;
            const slice = @min(remaining, 50);
            try state.gateway.io.sleep(.fromMilliseconds(slice), .awake);
            remaining -= slice;
        }
        if (heartbeatStopped(state)) return;
        if (!state.gateway.heartbeat_acked.load(.acquire)) return error.HeartbeatTimeout;
        const beat = try encodeHeartbeat(state.gateway.allocator, state.gateway.currentLastSeq());
        defer state.gateway.allocator.free(beat);
        state.gateway.heartbeat_acked.store(false, .release);
        try state.gateway.writeText(state.socket, beat);
    }
}

const DispatchQueue = struct {
    gateway: *Gateway,
    socket: *Socket,
    mutex: std.Io.Mutex = .init,
    cond: std.Io.Condition = .init,
    items: std.ArrayList([]u8) = .empty,
    thread: ?std.Thread = null,
    closed: bool = false,
    abandon: bool = false,
    joined: bool = false,
    failure: ?anyerror = null,

    fn start(self: *DispatchQueue) !void {
        self.thread = try std.Thread.spawn(.{}, dispatchLoop, .{self});
    }

    fn enqueue(self: *DispatchQueue, raw: []const u8) !void {
        const owned = try self.gateway.allocator.dupe(u8, raw);
        errdefer self.gateway.allocator.free(owned);
        self.mutex.lockUncancelable(self.gateway.io);
        if (self.closed) {
            self.mutex.unlock(self.gateway.io);
            return error.Disconnected;
        }
        if (self.items.items.len >= dispatch_queue_capacity) {
            self.abandon = true;
            self.closed = true;
            if (self.failure == null) self.failure = error.DispatchBacklog;
            self.cond.signal(self.gateway.io);
            self.mutex.unlock(self.gateway.io);
            // qq-api uses scoped logs. The live runtime rewrites them into the
            // structured operational format from the application log function.
            log.warn("dispatch backlog capacity={d}", .{dispatch_queue_capacity});
            self.socket.shutdown() catch |err| {
                log.warn("dispatch backlog shutdown failed: {s}", .{@errorName(err)});
            };
            return error.DispatchBacklog;
        }
        self.items.append(self.gateway.allocator, owned) catch |err| {
            self.mutex.unlock(self.gateway.io);
            return err;
        };
        self.gateway.noteDispatchQueueLen(self.items.items.len);
        self.cond.signal(self.gateway.io);
        self.mutex.unlock(self.gateway.io);
    }

    fn stopAndJoin(self: *DispatchQueue) void {
        if (self.joined) return;
        self.mutex.lockUncancelable(self.gateway.io);
        self.closed = true;
        self.cond.signal(self.gateway.io);
        self.mutex.unlock(self.gateway.io);
        if (self.thread == null) {
            for (self.items.items) |raw| self.gateway.allocator.free(raw);
            self.items.deinit(self.gateway.allocator);
            self.items = .empty;
            self.joined = true;
            return;
        }
        if (self.thread) |thread| {
            thread.join();
            self.thread = null;
        }
        for (self.items.items) |raw| self.gateway.allocator.free(raw);
        self.items.deinit(self.gateway.allocator);
        self.items = .empty;
        self.joined = true;
    }
};

fn dispatchLoop(queue: *DispatchQueue) void {
    while (true) {
        queue.mutex.lockUncancelable(queue.gateway.io);
        while (queue.items.items.len == 0 and !queue.closed) {
            queue.cond.waitUncancelable(queue.gateway.io, &queue.mutex);
        }
        if (queue.items.items.len == 0) {
            queue.mutex.unlock(queue.gateway.io);
            return;
        }
        // On backlog, finish the in-flight item so it can commit, then leave
        // the rest queued for Resume replay instead of draining them here.
        const abandon_after_item = queue.abandon;
        const raw = queue.items.orderedRemove(0);
        queue.mutex.unlock(queue.gateway.io);
        queue.gateway.handleQueuedDispatch(raw) catch |err| {
            if (queue.failure == null) queue.failure = err;
            queue.socket.shutdown() catch |shutdown_err| {
                log.warn("dispatch shutdown failed: {s}", .{@errorName(shutdown_err)});
            };
        };
        queue.gateway.allocator.free(raw);
        if (abandon_after_item) return;
        queue.mutex.lockUncancelable(queue.gateway.io);
        const abandoned = queue.abandon;
        queue.mutex.unlock(queue.gateway.io);
        if (abandoned) return;
    }
}

pub fn fetchGatewayUrl(
    allocator: std.mem.Allocator,
    http: *std.http.Client,
    tokens: *token.Manager,
    api_base: []const u8,
) ![]u8 {
    const access = try tokens.get();
    var auth_buf: [512]u8 = undefined;
    const authorization = try std.fmt.bufPrint(&auth_buf, "QQBot {s}", .{access});
    var url_writer: std.Io.Writer.Allocating = .init(allocator);
    defer url_writer.deinit();
    try url_writer.writer.print("{s}/gateway", .{api_base});

    var response_writer: std.Io.Writer.Allocating = .init(allocator);
    defer response_writer.deinit();
    const result = try http.fetch(.{
        .location = .{ .url = url_writer.written() },
        .method = .GET,
        .response_writer = &response_writer.writer,
        .headers = .{
            .authorization = .{ .override = authorization },
            .user_agent = .{ .override = "qq-api/0.1.0" },
        },
    });
    if (result.status == .too_many_requests) return error.GatewayRateLimited;
    if (result.status != .ok) return error.GatewayRequestFailed;

    var parsed = std.json.parseFromSlice(std.json.Value, allocator, response_writer.written(), .{}) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return error.InvalidGatewayResponse,
    };
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidGatewayResponse;
    const url_val = parsed.value.object.get("url") orelse return error.InvalidGatewayResponse;
    if (url_val != .string or url_val.string.len == 0) return error.InvalidGatewayResponse;
    return allocator.dupe(u8, url_val.string);
}

pub fn parseHello(allocator: std.mem.Allocator, bytes: []const u8) !Hello {
    var parsed = try event.parsePayload(allocator, bytes);
    defer parsed.deinit();
    if (parsed.payload.op != @backingInt(event.Opcode.hello)) return error.ExpectedHello;
    const HelloData = struct { heartbeat_interval: u32 };
    const data = try std.json.parseFromValueLeaky(HelloData, parsed.arena.allocator(), parsed.payload.d, .{
        .ignore_unknown_fields = true,
    });
    return .{ .heartbeat_interval = data.heartbeat_interval };
}

pub fn encodeIdentify(allocator: std.mem.Allocator, access_token: []const u8, intents: u32, shard: [2]u32) ![]u8 {
    var token_buf: [512]u8 = undefined;
    const identify_token = try std.fmt.bufPrint(&token_buf, "QQBot {s}", .{access_token});
    return encodeJson(allocator, .{
        .op = 2,
        .d = .{
            .token = identify_token,
            .intents = intents,
            .shard = shard,
            .properties = .{
                .@"$os" = "linux",
                .@"$browser" = "qq-api",
                .@"$device" = "qq-api",
            },
        },
    });
}

pub fn encodeHeartbeat(allocator: std.mem.Allocator, seq: ?i64) ![]u8 {
    if (seq) |value| {
        return encodeJson(allocator, .{ .op = 1, .d = value });
    }
    return encodeJson(allocator, .{ .op = 1, .d = null });
}

pub fn encodeResume(allocator: std.mem.Allocator, access_token: []const u8, session_id: []const u8, seq: ?i64) ![]u8 {
    var token_buf: [512]u8 = undefined;
    const resume_token = try std.fmt.bufPrint(&token_buf, "QQBot {s}", .{access_token});
    return encodeJson(allocator, .{
        .op = 6,
        .d = .{
            .token = resume_token,
            .session_id = session_id,
            .seq = seq,
        },
    });
}

fn encodeJson(allocator: std.mem.Allocator, value: anytype) ![]u8 {
    var writer: std.Io.Writer.Allocating = .init(allocator);
    errdefer writer.deinit();
    try std.json.Stringify.value(value, .{ .emit_null_optional_fields = true }, &writer.writer);
    return writer.toOwnedSlice();
}

const Socket = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    stream: std.Io.net.Stream,
    stream_reader: std.Io.net.Stream.Reader,
    stream_writer: std.Io.net.Stream.Writer,
    tls: ?std.crypto.tls.Client = null,
    ca_bundle: std.crypto.Certificate.Bundle = .empty,
    ca_lock: std.Io.RwLock = .init,
    read_buf: []u8,
    write_buf: []u8,
    tls_read_buf: []u8,
    tls_write_buf: []u8,
    stopped: std.atomic.Value(bool) = .init(false),
    close_code: u16 = 1005,

    fn connect(allocator: std.mem.Allocator, io: std.Io, url: []const u8) !*Socket {
        const uri = try std.Uri.parse(url);
        const tls = std.mem.eql(u8, uri.scheme, "wss") or std.mem.eql(u8, uri.scheme, "https");
        if (!tls and !std.mem.eql(u8, uri.scheme, "ws") and !std.mem.eql(u8, uri.scheme, "http")) {
            return error.UnsupportedGatewayScheme;
        }
        var host_buf: [std.Io.net.HostName.max_len]u8 = undefined;
        const host = try std.Io.net.HostName.fromUri(uri, &host_buf);
        const port: u16 = uri.port orelse if (tls) 443 else 80;
        const stream = try host.connect(io, port, .{ .mode = .stream });
        errdefer stream.close(io);
        enableTcpNoDelay(stream.socket.handle);

        const tls_len = std.crypto.tls.Client.min_buffer_len;
        const sock = try allocator.create(Socket);
        errdefer allocator.destroy(sock);
        sock.* = .{
            .allocator = allocator,
            .io = io,
            .stream = stream,
            .stream_reader = undefined,
            .stream_writer = undefined,
            .read_buf = try allocator.alloc(u8, 16 * 1024),
            .write_buf = try allocator.alloc(u8, 16 * 1024),
            .tls_read_buf = try allocator.alloc(u8, if (tls) tls_len + 16 * 1024 else 0),
            .tls_write_buf = try allocator.alloc(u8, if (tls) tls_len else 0),
        };
        errdefer sock.freeBuffers();

        sock.stream_reader = stream.reader(io, sock.read_buf);
        sock.stream_writer = stream.writer(io, sock.write_buf);

        if (tls) {
            const now = std.Io.Clock.real.now(io);
            try sock.ca_bundle.rescan(allocator, io, now);
            var entropy: [std.crypto.tls.Client.Options.entropy_len]u8 = undefined;
            io.random(&entropy);
            sock.tls = try std.crypto.tls.Client.init(
                &sock.stream_reader.interface,
                &sock.stream_writer.interface,
                .{
                    .host = .{ .explicit = host.bytes },
                    .ca = .{ .bundle = .{
                        .gpa = allocator,
                        .io = io,
                        .lock = &sock.ca_lock,
                        .bundle = &sock.ca_bundle,
                    } },
                    .read_buffer = sock.tls_read_buf,
                    .write_buffer = sock.tls_write_buf,
                    .entropy = &entropy,
                    .realtime_now = now,
                    .allow_truncation_attacks = true,
                },
            );
        }

        try sock.handshake(uri, host.bytes, port, tls);
        return sock;
    }

    fn handshake(self: *Socket, uri: std.Uri, host: []const u8, port: u16, tls: bool) !void {
        var key_raw: [16]u8 = undefined;
        self.io.random(&key_raw);
        var key_b64: [24]u8 = undefined;
        const key = std.base64.standard.Encoder.encode(&key_b64, &key_raw);

        var path_buf: [512]u8 = undefined;
        const path = try uri.path.toRaw(&path_buf);
        const path_text = if (path.len == 0) "/" else path;

        const out = self.writer();
        try out.print("GET {s} HTTP/1.1\r\n", .{path_text});
        if ((tls and port != 443) or (!tls and port != 80)) {
            try out.print("Host: {s}:{d}\r\n", .{ host, port });
        } else {
            try out.print("Host: {s}\r\n", .{host});
        }
        try out.writeAll("Upgrade: websocket\r\nConnection: Upgrade\r\n");
        try out.print("Sec-WebSocket-Key: {s}\r\n", .{key});
        try out.writeAll("Sec-WebSocket-Version: 13\r\n\r\n");
        try out.flush();

        var header_buf: [4096]u8 = undefined;
        const header = try readHttpHead(self.reader(), &header_buf);
        if (std.mem.indexOf(u8, header, " 101 ") == null) return error.WebSocketUpgradeFailed;

        var sha1 = std.crypto.hash.Sha1.init(.{});
        sha1.update(key);
        sha1.update("258EAFA5-E914-47DA-95CA-C5AB0DC85B11");
        var digest: [std.crypto.hash.Sha1.digest_length]u8 = undefined;
        sha1.final(&digest);
        var accept_buf: [28]u8 = undefined;
        const accept = std.base64.standard.Encoder.encode(&accept_buf, &digest);
        if (std.mem.indexOf(u8, header, accept) == null) return error.WebSocketAcceptMismatch;
    }

    fn reader(self: *Socket) *std.Io.Reader {
        if (self.tls) |*tls_client| return &tls_client.reader;
        return &self.stream_reader.interface;
    }

    fn writer(self: *Socket) *std.Io.Writer {
        if (self.tls) |*tls_client| return &tls_client.writer;
        return &self.stream_writer.interface;
    }

    fn writeText(self: *Socket, io: std.Io, text: []const u8) !void {
        var mask: [4]u8 = undefined;
        io.random(&mask);
        try writeClientFrame(self.writer(), text, .text, mask);
        try self.writer().flush();
        if (self.tls != null) try self.stream_writer.interface.flush();
    }

    fn readText(self: *Socket, allocator: std.mem.Allocator) ![]u8 {
        while (true) {
            const frame = try readServerFrame(self.reader(), allocator);
            defer allocator.free(frame.payload);
            switch (frame.opcode) {
                .text, .binary => return allocator.dupe(u8, frame.payload),
                .ping => {
                    var mask: [4]u8 = undefined;
                    self.io.random(&mask);
                    try writeClientFrame(self.writer(), frame.payload, .pong, mask);
                    try self.writer().flush();
                },
                .pong => {},
                .connection_close => {
                    self.close_code = parseCloseCode(frame.payload);
                    return error.ConnectionClose;
                },
                else => return error.UnexpectedOpCode,
            }
        }
    }

    fn shutdown(self: *Socket) !void {
        if (self.stopped.swap(true, .acq_rel)) return;
        try self.stream.shutdown(self.io, .both);
    }

    fn close(self: *Socket) void {
        self.shutdown() catch |err| {
            log.warn("gateway socket shutdown failed: {s}", .{@errorName(err)});
        };
        self.stream.close(self.io);
        self.ca_bundle.deinit(self.allocator);
        self.freeBuffers();
    }

    fn freeBuffers(self: *Socket) void {
        self.allocator.free(self.read_buf);
        self.allocator.free(self.write_buf);
        self.allocator.free(self.tls_read_buf);
        self.allocator.free(self.tls_write_buf);
    }
};

fn enableTcpNoDelay(handle: std.posix.socket_t) void {
    switch (builtin.os.tag) {
        .windows, .wasi => {},
        else => {
            const enabled: c_int = 1;
            std.posix.setsockopt(handle, std.posix.IPPROTO.TCP, std.posix.TCP.NODELAY, std.mem.asBytes(&enabled)) catch |err| {
                log.warn("tcp nodelay failed: {s}", .{@errorName(err)});
            };
        },
    }
}

const Opcode = std.http.Server.WebSocket.Opcode;

const Frame = struct {
    opcode: Opcode,
    payload: []u8,
};

fn writeClientFrame(writer: *std.Io.Writer, payload: []const u8, opcode: Opcode, mask: [4]u8) !void {
    try writer.writeByte(@bitCast(@as(std.http.Server.WebSocket.Header0, .{
        .opcode = opcode,
        .fin = true,
    })));
    switch (payload.len) {
        0...125 => try writer.writeByte(@bitCast(@as(std.http.Server.WebSocket.Header1, .{
            .payload_len = @fromBackingInt(@intCast(payload.len)),
            .mask = true,
        }))),
        126...0xffff => {
            try writer.writeByte(@bitCast(@as(std.http.Server.WebSocket.Header1, .{
                .payload_len = .len16,
                .mask = true,
            })));
            try writer.writeInt(u16, @intCast(payload.len), .big);
        },
        else => {
            try writer.writeByte(@bitCast(@as(std.http.Server.WebSocket.Header1, .{
                .payload_len = .len64,
                .mask = true,
            })));
            try writer.writeInt(u64, payload.len, .big);
        },
    }
    try writer.writeAll(&mask);
    for (payload, 0..) |byte, i| try writer.writeByte(byte ^ mask[i % 4]);
}

fn readServerFrame(reader: *std.Io.Reader, allocator: std.mem.Allocator) !Frame {
    const header = try reader.takeArray(2);
    const h0: std.http.Server.WebSocket.Header0 = @bitCast(header[0]);
    const h1: std.http.Server.WebSocket.Header1 = @bitCast(header[1]);
    if (!h0.fin) return error.FragmentedFrame;
    const len: usize = switch (h1.payload_len) {
        .len16 => try reader.takeInt(u16, .big),
        .len64 => std.math.cast(usize, try reader.takeInt(u64, .big)) orelse return error.MessageOversize,
        else => @backingInt(h1.payload_len),
    };
    if (len > 1024 * 1024) return error.MessageOversize;
    var mask: [4]u8 = .{ 0, 0, 0, 0 };
    if (h1.mask) mask = (try reader.takeArray(4)).*;
    const payload = try allocator.alloc(u8, len);
    errdefer allocator.free(payload);
    try reader.readSliceAll(payload);
    if (h1.mask) {
        for (payload, 0..) |*byte, i| byte.* ^= mask[i % 4];
    }
    return .{ .opcode = h0.opcode, .payload = payload };
}

fn readHttpHead(reader: *std.Io.Reader, buf: []u8) ![]const u8 {
    var n: usize = 0;
    while (n < buf.len) {
        buf[n] = try reader.takeByte();
        n += 1;
        if (n >= 4 and std.mem.eql(u8, buf[n - 4 .. n], "\r\n\r\n")) return buf[0..n];
    }
    return error.HttpHeadersOversize;
}

test "hello identify heartbeat resume payloads" {
    const hello = try parseHello(std.testing.allocator, "{\"op\":10,\"d\":{\"heartbeat_interval\":45000}}");
    try std.testing.expectEqual(@as(u32, 45000), hello.heartbeat_interval);

    const identify = try encodeIdentify(std.testing.allocator, "tok", intent_group_and_c2c, default_shard);
    defer std.testing.allocator.free(identify);
    try std.testing.expect(std.mem.indexOf(u8, identify, "\"op\":2") != null);
    try std.testing.expect(std.mem.indexOf(u8, identify, "QQBot tok") != null);
    try std.testing.expect(std.mem.indexOf(u8, identify, "33554432") != null);

    const beat = try encodeHeartbeat(std.testing.allocator, 7);
    defer std.testing.allocator.free(beat);
    try std.testing.expectEqualStrings("{\"op\":1,\"d\":7}", beat);

    const beat_null = try encodeHeartbeat(std.testing.allocator, null);
    defer std.testing.allocator.free(beat_null);
    try std.testing.expectEqualStrings("{\"op\":1,\"d\":null}", beat_null);

    const resume_payload = try encodeResume(std.testing.allocator, "tok", "sess", 7);
    defer std.testing.allocator.free(resume_payload);
    try std.testing.expect(std.mem.indexOf(u8, resume_payload, "\"op\":6") != null);
    try std.testing.expect(std.mem.indexOf(u8, resume_payload, "sess") != null);
    try std.testing.expect(std.mem.indexOf(u8, resume_payload, "\"seq\":7") != null);
    try std.testing.expect(std.mem.indexOf(u8, resume_payload, "QQBot tok") != null);

    const resume_null = try encodeResume(std.testing.allocator, "tok", "sess", null);
    defer std.testing.allocator.free(resume_null);
    try std.testing.expect(std.mem.indexOf(u8, resume_null, "\"seq\":null") != null);
}

fn testGateway() Gateway {
    return .{
        .allocator = std.testing.allocator,
        .io = std.testing.io,
        .http = undefined,
        .tokens = undefined,
        .api_base = "http://127.0.0.1",
        .options = .{},
    };
}

test "READY stores session and sequence for later resume" {
    var gw = testGateway();
    defer gw.deinit();

    try gw.handlePayload(null, "{\"op\":0,\"s\":4,\"t\":\"READY\",\"d\":{\"session_id\":\"sess-9\"}}");
    try std.testing.expectEqualStrings("sess-9", gw.session_id.?);
    try std.testing.expectEqual(@as(?i64, 4), gw.last_seq);

    try gw.handlePayload(null, "{\"op\":0,\"s\":5,\"t\":\"RESUMED\",\"d\":{}}");
    try std.testing.expectEqualStrings("sess-9", gw.session_id.?);
    try std.testing.expectEqual(@as(?i64, 5), gw.last_seq);

    try gw.handlePayload(null, "{\"op\":0,\"s\":6,\"t\":\"READY\",\"d\":{\"session_id\":\"sess-10\"}}");
    try std.testing.expectEqualStrings("sess-10", gw.session_id.?);
    try std.testing.expect(gw.committed_seq == null);
}

test "malformed dispatch is skipped without ending the session" {
    var gw = testGateway();
    defer gw.deinit();
    try gw.handlePayload(null, "{\"op\":0,\"s\":1,\"t\":\"READY\",\"d\":{\"session_id\":\"sess-1\"}}");
    try gw.handlePayload(null, "{\"id\":\"e-bad\",\"op\":0,\"s\":2,\"t\":\"C2C_MESSAGE_CREATE\",\"d\":{}}");
    try std.testing.expectEqualStrings("sess-1", gw.session_id.?);
    try std.testing.expectEqual(@as(?i64, 2), gw.committed_seq);
    try std.testing.expectEqual(@as(?i64, 2), gw.last_seq);
}

test "dispatch without an event type does not end the session" {
    var gw = testGateway();
    defer gw.deinit();
    try gw.handlePayload(null, "{\"op\":0,\"s\":1,\"t\":\"READY\",\"d\":{\"session_id\":\"sess-1\"}}");
    try gw.handlePayload(null, "{\"id\":\"e-none\",\"op\":0,\"s\":4,\"d\":{\"id\":\"m1\"}}");
    try std.testing.expectEqualStrings("sess-1", gw.session_id.?);
    try std.testing.expectEqual(@as(?i64, 4), gw.committed_seq);
    try std.testing.expectEqual(@as(?i64, 4), gw.last_seq);
}

test "reconnect opcode keeps session for resume" {
    var gw = testGateway();
    defer gw.deinit();
    try gw.handlePayload(null, "{\"op\":0,\"s\":1,\"t\":\"READY\",\"d\":{\"session_id\":\"sess-1\"}}");
    try std.testing.expectError(error.ReconnectRequested, gw.handlePayload(null, "{\"op\":7}"));
    try std.testing.expectEqualStrings("sess-1", gw.session_id.?);
    try std.testing.expectEqual(@as(?i64, 1), gw.last_seq);
}

test "invalid session false clears resume state" {
    var gw = testGateway();
    defer gw.deinit();
    try gw.handlePayload(null, "{\"op\":0,\"s\":3,\"t\":\"READY\",\"d\":{\"session_id\":\"sess-3\"}}");
    try std.testing.expectError(error.InvalidSession, gw.handlePayload(null, "{\"op\":9,\"d\":false}"));
    try std.testing.expect(gw.session_id == null);
    try std.testing.expect(gw.last_seq == null);
}

test "invalid session true still drops resume state" {
    var gw = testGateway();
    defer gw.deinit();
    try gw.handlePayload(null, "{\"op\":0,\"s\":8,\"t\":\"READY\",\"d\":{\"session_id\":\"sess-8\"}}");
    try std.testing.expectError(error.InvalidSession, gw.handlePayload(null, "{\"op\":9,\"d\":true}"));
    try std.testing.expect(gw.session_id == null);
    try std.testing.expect(gw.last_seq == null);
}

test "invalid session without boolean clears resume state" {
    var gw = testGateway();
    defer gw.deinit();
    try gw.handlePayload(null, "{\"op\":0,\"s\":2,\"t\":\"READY\",\"d\":{\"session_id\":\"sess-2\"}}");
    try std.testing.expectError(error.InvalidSession, gw.handlePayload(null, "{\"op\":9,\"d\":null}"));
    try std.testing.expect(gw.session_id == null);
    try std.testing.expect(gw.last_seq == null);
}

test "intent covers C2C and group at messages" {
    try std.testing.expectEqual(@as(u32, 1 << 25), intent_group_and_c2c);
}

test "close frame payload keeps the status code" {
    var payload: [2]u8 = undefined;
    std.mem.writeInt(u16, &payload, 4009, .big);
    try std.testing.expectEqual(@as(u16, 4009), parseCloseCode(&payload));
    try std.testing.expectEqual(@as(u16, 1005), parseCloseCode(&.{}));
}

test "close code table matches the edge contract" {
    try std.testing.expect(classifyClose(4009) == .resume_session);
    try std.testing.expect(classifyClose(4008) == .resume_or_identify);
    try std.testing.expect(classifyClose(4006) == .identify);
    try std.testing.expect(classifyClose(4007) == .identify);
    try std.testing.expect(classifyClose(4900) == .identify);
    try std.testing.expect(classifyClose(4913) == .identify);
    try std.testing.expect(classifyClose(4914) == .stop);
    try std.testing.expect(classifyClose(4915) == .stop);
    try std.testing.expect(classifyClose(4001) == .fatal);
    try std.testing.expect(classifyClose(4002) == .fatal);
    try std.testing.expect(classifyClose(4010) == .fatal);
    try std.testing.expect(classifyClose(4014) == .fatal);
}

test "applyClose identifies after 4006 and stops on 4914" {
    var gw = testGateway();
    defer gw.deinit();
    try gw.handlePayload(null, "{\"op\":0,\"s\":1,\"t\":\"READY\",\"d\":{\"session_id\":\"sess-1\"}}");
    gw.commitSeq(1);
    try gw.applyClose(4006);
    try std.testing.expect(gw.session_id == null);
    try std.testing.expect(gw.committed_seq == null);

    try gw.handlePayload(null, "{\"op\":0,\"s\":1,\"t\":\"READY\",\"d\":{\"session_id\":\"sess-1\"}}");
    gw.commitSeq(1);
    try std.testing.expectError(error.GatewayStopped, gw.applyClose(4914));
    try std.testing.expectError(error.GatewayFatal, gw.applyClose(4001));
    try gw.applyClose(4009);
    try std.testing.expectEqualStrings("sess-1", gw.session_id.?);
    try std.testing.expectEqual(@as(?i64, 1), gw.committed_seq);

    try gw.applyClose(4008);
    try std.testing.expectEqualStrings("sess-1", gw.session_id.?);
    try std.testing.expectEqual(@as(?i64, 1), gw.committed_seq);
    try std.testing.expect(gw.rate_limit_wait);
}

const MockGateway = struct {
    io: std.Io,
    server: std.Io.net.Server,
    stop: std.atomic.Value(bool) = .init(false),
    saw_identify: std.atomic.Value(bool) = .init(false),
    saw_heartbeat: std.atomic.Value(bool) = .init(false),
    serve_error: ?anyerror = null,
};

fn mockGatewayServe(state: *MockGateway) void {
    while (!state.stop.load(.acquire)) {
        const stream = state.server.accept(state.io) catch |err| {
            if (!state.stop.load(.acquire) and state.serve_error == null) state.serve_error = err;
            return;
        };
        enableTcpNoDelay(stream.socket.handle);
        handleMockGateway(state, stream) catch |err| {
            if (!state.stop.load(.acquire)) state.serve_error = err;
        };
        stream.close(state.io);
    }
}

fn peerClosed(err: anyerror) bool {
    return err == error.EndOfStream or err == error.ConnectionResetByPeer or err == error.BrokenPipe;
}

fn handleMockGateway(state: *MockGateway, stream: std.Io.net.Stream) !void {
    var recv_buf: [8192]u8 = undefined;
    var send_buf: [8192]u8 = undefined;
    var reader = stream.reader(state.io, &recv_buf);
    var writer = stream.writer(state.io, &send_buf);
    var http_server = std.http.Server.init(&reader.interface, &writer.interface);
    var request = http_server.receiveHead() catch |err| {
        if (peerClosed(err)) return;
        return err;
    };
    if (std.mem.eql(u8, request.head.target, "/gateway")) {
        try request.respond("{\"url\":\"ws://127.0.0.1/unused\"}", .{
            .extra_headers = &.{.{ .name = "content-type", .value = "application/json" }},
        });
        return;
    }

    const upgrade = request.upgradeRequested();
    const key = switch (upgrade) {
        .websocket => |k| k orelse return error.MissingKey,
        else => return error.NotWebsocket,
    };
    var ws = try request.respondWebSocket(.{ .key = key });
    try ws.flush();
    try ws.writeMessage("{\"op\":10,\"d\":{\"heartbeat_interval\":200}}", .text);

    const identify = ws.readSmallMessage() catch |err| {
        if (peerClosed(err)) return;
        return err;
    };
    if (std.mem.indexOf(u8, identify.data, "\"op\":2") != null) state.saw_identify.store(true, .release);
    try ws.writeMessage("{\"op\":0,\"s\":1,\"t\":\"READY\",\"d\":{\"session_id\":\"sess-1\"}}", .text);
    try ws.writeMessage("{\"id\":\"e1\",\"op\":0,\"s\":2,\"t\":\"C2C_MESSAGE_CREATE\",\"d\":{\"id\":\"m1\",\"content\":\"hi\",\"author\":{\"user_openid\":\"U\"}}}", .text);
    try ws.writeMessage("{\"id\":\"e2\",\"op\":0,\"s\":3,\"t\":\"GROUP_AT_MESSAGE_CREATE\",\"d\":{\"id\":\"m2\",\"content\":\"yo\",\"group_openid\":\"G\",\"author\":{\"member_openid\":\"M\"}}}", .text);

    const heartbeat = ws.readSmallMessage() catch |err| {
        if (peerClosed(err)) return;
        return err;
    };
    if (std.mem.indexOf(u8, heartbeat.data, "\"op\":1") != null) {
        state.saw_heartbeat.store(true, .release);
        try ws.writeMessage("{\"op\":11}", .text);
    }
}

test "local gateway mock identify and dispatch" {
    const io = std.testing.io;
    var state: MockGateway = .{ .io = io, .server = undefined };
    const addr = try std.Io.net.IpAddress.parseIp4("127.0.0.1", 0);
    state.server = try addr.listen(io, .{ .reuse_address = true });
    const port = state.server.socket.address.getPort();
    defer state.server.deinit(io);
    const thread = try std.Thread.spawn(.{}, mockGatewayServe, .{&state});
    defer {
        state.stop.store(true, .release);
        if (std.Io.net.IpAddress.parseIp4("127.0.0.1", port)) |wake| {
            if (wake.connect(io, .{ .mode = .stream })) |stream| {
                stream.close(io);
            } else |err| {
                if (state.serve_error == null) state.serve_error = err;
            }
        } else |err| {
            if (state.serve_error == null) state.serve_error = err;
        }
        thread.join();
        if (state.serve_error) |err| {
            std.debug.print("identify mock handler failed: {s}\n", .{@errorName(err)});
            unreachable;
        }
    }

    var url_buf: [64]u8 = undefined;
    const ws_url = try std.fmt.bufPrint(&url_buf, "ws://127.0.0.1:{d}/websocket", .{port});
    const sock = try Socket.connect(std.testing.allocator, io, ws_url);
    defer {
        sock.close();
        std.testing.allocator.destroy(sock);
    }
    const hello_text = try sock.readText(std.testing.allocator);
    defer std.testing.allocator.free(hello_text);
    const hello = try parseHello(std.testing.allocator, hello_text);
    try std.testing.expectEqual(@as(u32, 200), hello.heartbeat_interval);

    const identify = try encodeIdentify(std.testing.allocator, "tok", intent_group_and_c2c, default_shard);
    defer std.testing.allocator.free(identify);
    try sock.writeText(io, identify);

    const ready = try sock.readText(std.testing.allocator);
    defer std.testing.allocator.free(ready);
    try std.testing.expect(std.mem.indexOf(u8, ready, "READY") != null);

    const c2c = try sock.readText(std.testing.allocator);
    defer std.testing.allocator.free(c2c);
    var c2c_event = try event.parseEvent(std.testing.allocator, c2c);
    defer c2c_event.deinit();
    try std.testing.expect(c2c_event.event == .c2c_message_create);

    const group = try sock.readText(std.testing.allocator);
    defer std.testing.allocator.free(group);
    var group_event = try event.parseEvent(std.testing.allocator, group);
    defer group_event.deinit();
    try std.testing.expect(group_event.event == .group_at_message_create);
    try std.testing.expect(state.saw_identify.load(.acquire));

    const beat = try encodeHeartbeat(std.testing.allocator, 3);
    defer std.testing.allocator.free(beat);
    try sock.writeText(io, beat);
    const ack = try sock.readText(std.testing.allocator);
    defer std.testing.allocator.free(ack);
    try std.testing.expect(std.mem.indexOf(u8, ack, "\"op\":11") != null);
    try std.testing.expect(state.saw_heartbeat.load(.acquire));
}

const ResumeScenario = enum {
    reconnect_then_resume,
    invalid_then_identify,
    invalid_then_resume,
    drop_before_ready,
    hold,
};

const ResumeMock = struct {
    io: std.Io,
    server: std.Io.net.Server,
    port: u16 = 0,
    scenario: ResumeScenario,
    close_code: ?u16 = null,
    drop_count: u32 = 0,
    ack_heartbeats: bool = true,
    send_dispatch: bool = false,
    dispatch_burst: u32 = 0,
    heartbeat_interval_ms: u32 = 100,
    stop: std.atomic.Value(bool) = .init(false),
    ws_hits: std.atomic.Value(u32) = .init(0),
    gateway_hits: std.atomic.Value(u32) = .init(0),
    gateway_fail_remaining: std.atomic.Value(u32) = .init(0),
    gateway_invalid_remaining: std.atomic.Value(u32) = .init(0),
    saw_identify: std.atomic.Value(bool) = .init(false),
    saw_resume: std.atomic.Value(bool) = .init(false),
    saw_heartbeat: std.atomic.Value(bool) = .init(false),
    resume_has_session: std.atomic.Value(bool) = .init(false),
    resume_has_seq: std.atomic.Value(bool) = .init(false),
    serve_error: ?anyerror = null,
};

fn resumeMockServe(state: *ResumeMock) void {
    while (!state.stop.load(.acquire)) {
        const stream = state.server.accept(state.io) catch |err| {
            if (!state.stop.load(.acquire) and state.serve_error == null) state.serve_error = err;
            return;
        };
        enableTcpNoDelay(stream.socket.handle);
        handleResumeMock(state, stream) catch |err| {
            if (!state.stop.load(.acquire)) state.serve_error = err;
        };
        stream.close(state.io);
    }
}

fn handleResumeMock(state: *ResumeMock, stream: std.Io.net.Stream) !void {
    var recv_buf: [8192]u8 = undefined;
    var send_buf: [8192]u8 = undefined;
    var reader = stream.reader(state.io, &recv_buf);
    var writer = stream.writer(state.io, &send_buf);
    var http_server = std.http.Server.init(&reader.interface, &writer.interface);

    while (true) {
        var request = http_server.receiveHead() catch |err| {
            if (peerClosed(err)) return;
            return err;
        };
        const upgrade = request.upgradeRequested();
        switch (upgrade) {
            .websocket => |key_opt| {
                const key = key_opt orelse return error.MissingKey;
                var ws = try request.respondWebSocket(.{ .key = key });
                try ws.flush();
                try serveResumeSocket(state, &ws);
                return;
            },
            else => {},
        }

        if (std.mem.eql(u8, request.head.target, "/app/getAppAccessToken")) {
            try request.respond("{\"access_token\":\"tok_live\",\"expires_in\":\"7200\"}", .{
                .keep_alive = false,
                .extra_headers = &.{.{ .name = "content-type", .value = "application/json" }},
            });
            return;
        }
        if (std.mem.eql(u8, request.head.target, "/gateway")) {
            _ = state.gateway_hits.fetchAdd(1, .acq_rel);
            if (state.gateway_fail_remaining.load(.acquire) > 0) {
                _ = state.gateway_fail_remaining.fetchSub(1, .acq_rel);
                try request.respond("{\"message\":\"rate limited\",\"err_code\":40023001}", .{
                    .status = .too_many_requests,
                    .keep_alive = false,
                    .extra_headers = &.{.{ .name = "content-type", .value = "application/json" }},
                });
                return;
            }
            if (state.gateway_invalid_remaining.load(.acquire) > 0) {
                _ = state.gateway_invalid_remaining.fetchSub(1, .acq_rel);
                try request.respond("{", .{
                    .keep_alive = false,
                    .extra_headers = &.{.{ .name = "content-type", .value = "application/json" }},
                });
                return;
            }
            var body_buf: [96]u8 = undefined;
            const body = try std.fmt.bufPrint(&body_buf, "{{\"url\":\"ws://127.0.0.1:{d}/\"}}", .{state.port});
            try request.respond(body, .{
                .keep_alive = false,
                .extra_headers = &.{.{ .name = "content-type", .value = "application/json" }},
            });
            return;
        }
        try request.respond("not found", .{ .status = .not_found, .keep_alive = false });
        return;
    }
}

fn serveResumeSocket(state: *ResumeMock, ws: *std.http.Server.WebSocket) !void {
    const hit = state.ws_hits.fetchAdd(1, .acq_rel);
    var hello_buf: [64]u8 = undefined;
    const hello = try std.fmt.bufPrint(&hello_buf, "{{\"op\":10,\"d\":{{\"heartbeat_interval\":{d}}}}}", .{state.heartbeat_interval_ms});
    try ws.writeMessage(hello, .text);
    const first = ws.readSmallMessage() catch |err| {
        if (peerClosed(err)) return;
        return err;
    };
    if (std.mem.indexOf(u8, first.data, "\"op\":2") != null) {
        state.saw_identify.store(true, .release);
    }
    if (std.mem.indexOf(u8, first.data, "\"op\":6") != null) {
        state.saw_resume.store(true, .release);
        if (std.mem.indexOf(u8, first.data, "sess-1") != null) {
            state.resume_has_session.store(true, .release);
        }
        if (std.mem.indexOf(u8, first.data, "\"seq\":1") != null or std.mem.indexOf(u8, first.data, "\"seq\":2") != null) {
            state.resume_has_seq.store(true, .release);
        }
    }

    if (state.scenario == .drop_before_ready and hit < state.drop_count) {
        return;
    }

    const first_healthy = hit == 0 or (state.scenario == .drop_before_ready and hit == state.drop_count);
    if (first_healthy) {
        try ws.writeMessage("{\"op\":0,\"s\":1,\"t\":\"READY\",\"d\":{\"session_id\":\"sess-1\"}}", .text);
        if (state.close_code) |code| {
            if (state.send_dispatch) {
                try ws.writeMessage("{\"id\":\"e1\",\"op\":0,\"s\":2,\"t\":\"C2C_MESSAGE_CREATE\",\"d\":{\"id\":\"m1\",\"content\":\"hi\",\"author\":{\"user_openid\":\"U\"}}}", .text);
            }
            var payload: [2]u8 = undefined;
            std.mem.writeInt(u16, &payload, code, .big);
            try ws.writeMessage(&payload, .connection_close);
            return;
        }
        switch (state.scenario) {
            .reconnect_then_resume, .drop_before_ready => try ws.writeMessage("{\"op\":7}", .text),
            .invalid_then_identify => try ws.writeMessage("{\"op\":9,\"d\":false}", .text),
            .invalid_then_resume => try ws.writeMessage("{\"op\":9,\"d\":true}", .text),
            .hold => {
                if (state.dispatch_burst > 0) {
                    var burst_index: u32 = 0;
                    while (burst_index < state.dispatch_burst) : (burst_index += 1) {
                        var burst_buf: [256]u8 = undefined;
                        const burst = try std.fmt.bufPrint(&burst_buf, "{{\"id\":\"e{d}\",\"op\":0,\"s\":{d},\"t\":\"C2C_MESSAGE_CREATE\",\"d\":{{\"id\":\"m{d}\",\"content\":\"hi\",\"author\":{{\"user_openid\":\"U\"}}}}}}", .{
                            burst_index + 1,
                            burst_index + 2,
                            burst_index + 1,
                        });
                        try ws.writeMessage(burst, .text);
                    }
                } else if (state.send_dispatch) {
                    try ws.writeMessage("{\"id\":\"e1\",\"op\":0,\"s\":2,\"t\":\"C2C_MESSAGE_CREATE\",\"d\":{\"id\":\"m1\",\"content\":\"hi\",\"author\":{\"user_openid\":\"U\"}}}", .text);
                }
            },
        }
        while (true) {
            const message = ws.readSmallMessage() catch |err| {
                if (peerClosed(err)) break;
                return err;
            };
            if (std.mem.indexOf(u8, message.data, "\"op\":1") != null) {
                state.saw_heartbeat.store(true, .release);
                if (state.ack_heartbeats) try ws.writeMessage("{\"op\":11}", .text);
            }
        }
        return;
    }

    try ws.writeMessage("{\"op\":0,\"t\":\"RESUMED\",\"d\":{}}", .text);
    if (state.scenario != .hold) return;
    while (true) {
        const message = ws.readSmallMessage() catch |err| {
            if (peerClosed(err)) break;
            return err;
        };
        if (std.mem.indexOf(u8, message.data, "\"op\":1") != null) {
            state.saw_heartbeat.store(true, .release);
            if (state.ack_heartbeats) try ws.writeMessage("{\"op\":11}", .text);
        }
    }
}

fn startResumeMock(state: *ResumeMock) !u16 {
    const addr = try std.Io.net.IpAddress.parseIp4("127.0.0.1", 0);
    state.server = try addr.listen(state.io, .{ .reuse_address = true });
    state.port = state.server.socket.address.getPort();
    return state.port;
}

fn stopResumeMock(state: *ResumeMock, thread: std.Thread) void {
    state.stop.store(true, .release);
    if (std.Io.net.IpAddress.parseIp4("127.0.0.1", state.port)) |wake| {
        if (wake.connect(state.io, .{ .mode = .stream })) |stream| {
            stream.close(state.io);
        } else |err| {
            if (state.serve_error == null) state.serve_error = err;
        }
    } else |err| {
        if (state.serve_error == null) state.serve_error = err;
    }
    thread.join();
    if (state.serve_error) |err| {
        std.debug.print("resume mock handler failed: {s}\n", .{@errorName(err)});
        unreachable;
    }
}

test "gateway reconnect then resume uses stored session" {
    const io = std.testing.io;
    var state: ResumeMock = .{
        .io = io,
        .server = undefined,
        .scenario = .reconnect_then_resume,
    };
    const port = try startResumeMock(&state);
    defer state.server.deinit(io);
    const thread = try std.Thread.spawn(.{}, resumeMockServe, .{&state});
    defer stopResumeMock(&state, thread);

    var http: std.http.Client = .{ .allocator = std.testing.allocator, .io = io };
    defer http.deinit();
    var base_buf: [64]u8 = undefined;
    const api_base = try std.fmt.bufPrint(&base_buf, "http://127.0.0.1:{d}", .{port});
    var tokens: token.Manager = .{
        .allocator = std.testing.allocator,
        .io = io,
        .http = &http,
        .api_base = api_base,
        .credentials = .{ .app_id = "app", .client_secret = "secretsecretsecretsecretsecr" },
    };
    defer tokens.deinit();

    var gw: Gateway = .{
        .allocator = std.testing.allocator,
        .io = io,
        .http = &http,
        .tokens = &tokens,
        .api_base = api_base,
        .options = .{},
    };
    defer gw.deinit();

    try std.testing.expectError(error.ReconnectRequested, gw.runOnce());
    try std.testing.expect(state.saw_identify.load(.acquire));
    try std.testing.expect(!state.saw_resume.load(.acquire));
    try std.testing.expectEqualStrings("sess-1", gw.session_id.?);
    try std.testing.expectEqual(@as(?i64, 1), gw.last_seq);

    gw.commitSeq(1);
    try std.testing.expectError(error.Disconnected, gw.runOnce());
    try std.testing.expect(state.saw_resume.load(.acquire));
    try std.testing.expect(state.resume_has_session.load(.acquire));
    try std.testing.expect(state.resume_has_seq.load(.acquire));
}

test "reconnect without committed seq identifies instead of resume" {
    const io = std.testing.io;
    var state: ResumeMock = .{
        .io = io,
        .server = undefined,
        .scenario = .reconnect_then_resume,
    };
    const port = try startResumeMock(&state);
    defer state.server.deinit(io);
    const thread = try std.Thread.spawn(.{}, resumeMockServe, .{&state});
    defer stopResumeMock(&state, thread);

    var http: std.http.Client = .{ .allocator = std.testing.allocator, .io = io };
    defer http.deinit();
    var base_buf: [64]u8 = undefined;
    const api_base = try std.fmt.bufPrint(&base_buf, "http://127.0.0.1:{d}", .{port});
    var tokens: token.Manager = .{
        .allocator = std.testing.allocator,
        .io = io,
        .http = &http,
        .api_base = api_base,
        .credentials = .{ .app_id = "app", .client_secret = "secretsecretsecretsecretsecr" },
    };
    defer tokens.deinit();

    var gw: Gateway = .{
        .allocator = std.testing.allocator,
        .io = io,
        .http = &http,
        .tokens = &tokens,
        .api_base = api_base,
        .options = .{},
    };
    defer gw.deinit();

    try std.testing.expectError(error.ReconnectRequested, gw.runOnce());
    try std.testing.expectEqual(@as(?i64, 1), gw.last_seq);
    try std.testing.expect(gw.committed_seq == null);

    state.saw_identify.store(false, .release);
    try std.testing.expectError(error.Disconnected, gw.runOnce());
    try std.testing.expect(state.saw_identify.load(.acquire));
    try std.testing.expect(!state.saw_resume.load(.acquire));
}

test "non-resumable invalid session identifies again" {
    const io = std.testing.io;
    var state: ResumeMock = .{
        .io = io,
        .server = undefined,
        .scenario = .invalid_then_identify,
    };
    const port = try startResumeMock(&state);
    defer state.server.deinit(io);
    const thread = try std.Thread.spawn(.{}, resumeMockServe, .{&state});
    defer stopResumeMock(&state, thread);

    var http: std.http.Client = .{ .allocator = std.testing.allocator, .io = io };
    defer http.deinit();
    var base_buf: [64]u8 = undefined;
    const api_base = try std.fmt.bufPrint(&base_buf, "http://127.0.0.1:{d}", .{port});
    var tokens: token.Manager = .{
        .allocator = std.testing.allocator,
        .io = io,
        .http = &http,
        .api_base = api_base,
        .credentials = .{ .app_id = "app", .client_secret = "secretsecretsecretsecretsecr" },
    };
    defer tokens.deinit();

    var gw: Gateway = .{
        .allocator = std.testing.allocator,
        .io = io,
        .http = &http,
        .tokens = &tokens,
        .api_base = api_base,
        .options = .{},
    };
    defer gw.deinit();

    try std.testing.expectError(error.InvalidSession, gw.runOnce());
    try std.testing.expect(gw.session_id == null);
    try std.testing.expect(state.saw_identify.load(.acquire));

    state.saw_identify.store(false, .release);
    try std.testing.expectError(error.Disconnected, gw.runOnce());
    try std.testing.expect(state.saw_identify.load(.acquire));
    try std.testing.expect(!state.saw_resume.load(.acquire));
}

test "invalid session identifies again even when d is true" {
    const io = std.testing.io;
    var state: ResumeMock = .{
        .io = io,
        .server = undefined,
        .scenario = .invalid_then_resume,
    };
    const port = try startResumeMock(&state);
    defer state.server.deinit(io);
    const thread = try std.Thread.spawn(.{}, resumeMockServe, .{&state});
    defer stopResumeMock(&state, thread);

    var http: std.http.Client = .{ .allocator = std.testing.allocator, .io = io };
    defer http.deinit();
    var base_buf: [64]u8 = undefined;
    const api_base = try std.fmt.bufPrint(&base_buf, "http://127.0.0.1:{d}", .{port});
    var tokens: token.Manager = .{
        .allocator = std.testing.allocator,
        .io = io,
        .http = &http,
        .api_base = api_base,
        .credentials = .{ .app_id = "app", .client_secret = "secretsecretsecretsecretsecr" },
    };
    defer tokens.deinit();

    var gw: Gateway = .{
        .allocator = std.testing.allocator,
        .io = io,
        .http = &http,
        .tokens = &tokens,
        .api_base = api_base,
        .options = .{},
    };
    defer gw.deinit();

    try std.testing.expectError(error.InvalidSession, gw.runOnce());
    try std.testing.expect(gw.session_id == null);

    state.saw_identify.store(false, .release);
    try std.testing.expectError(error.Disconnected, gw.runOnce());
    try std.testing.expect(state.saw_identify.load(.acquire));
    try std.testing.expect(!state.saw_resume.load(.acquire));
}

fn startCloseGateway(state: *ResumeMock, gw: *Gateway, tokens: *token.Manager, http: *std.http.Client, api_base: []const u8) void {
    gw.* = .{
        .allocator = std.testing.allocator,
        .io = state.io,
        .http = http,
        .tokens = tokens,
        .api_base = api_base,
        .options = .{
            .reconnect_backoff_ms = 1,
            .gateway_fetch_min_interval_ms = 0,
        },
    };
}

fn commitDurableSeq(ctx: ?*anyopaque, parsed: *event.ParsedEvent) void {
    const gw: *Gateway = @ptrCast(@alignCast(ctx.?));
    if (parsed.sequence) |seq| gw.commitSeq(seq);
}

test "close 4009 resumes only after committed seq" {
    const io = std.testing.io;
    var state: ResumeMock = .{
        .io = io,
        .server = undefined,
        .scenario = .reconnect_then_resume,
        .close_code = 4009,
    };
    const port = try startResumeMock(&state);
    defer state.server.deinit(io);
    const thread = try std.Thread.spawn(.{}, resumeMockServe, .{&state});
    defer stopResumeMock(&state, thread);

    var http: std.http.Client = .{ .allocator = std.testing.allocator, .io = io };
    defer http.deinit();
    var base_buf: [64]u8 = undefined;
    const api_base = try std.fmt.bufPrint(&base_buf, "http://127.0.0.1:{d}", .{port});
    var tokens: token.Manager = .{
        .allocator = std.testing.allocator,
        .io = io,
        .http = &http,
        .api_base = api_base,
        .credentials = .{ .app_id = "app", .client_secret = "secretsecretsecretsecretsecr" },
    };
    defer tokens.deinit();
    var gw: Gateway = undefined;
    startCloseGateway(&state, &gw, &tokens, &http, api_base);
    defer gw.deinit();

    try std.testing.expectError(error.Disconnected, gw.runOnce());
    try std.testing.expectEqual(@as(?u16, 4009), gw.last_close_code);
    try std.testing.expectEqualStrings("sess-1", gw.session_id.?);
    gw.commitSeq(1);

    try std.testing.expectError(error.Disconnected, gw.runOnce());
    try std.testing.expect(state.saw_resume.load(.acquire));
    try std.testing.expect(state.resume_has_seq.load(.acquire));
}

test "close 4008 keeps the session for resume" {
    const io = std.testing.io;
    var state: ResumeMock = .{
        .io = io,
        .server = undefined,
        .scenario = .reconnect_then_resume,
        .close_code = 4008,
        .send_dispatch = true,
    };
    const port = try startResumeMock(&state);
    defer state.server.deinit(io);
    const thread = try std.Thread.spawn(.{}, resumeMockServe, .{&state});
    defer stopResumeMock(&state, thread);

    var http: std.http.Client = .{ .allocator = std.testing.allocator, .io = io };
    defer http.deinit();
    var base_buf: [64]u8 = undefined;
    const api_base = try std.fmt.bufPrint(&base_buf, "http://127.0.0.1:{d}", .{port});
    var tokens: token.Manager = .{
        .allocator = std.testing.allocator,
        .io = io,
        .http = &http,
        .api_base = api_base,
        .credentials = .{ .app_id = "app", .client_secret = "secretsecretsecretsecretsecr" },
    };
    defer tokens.deinit();
    var gw: Gateway = undefined;
    startCloseGateway(&state, &gw, &tokens, &http, api_base);
    gw.options.handler = commitDurableSeq;
    gw.options.handler_ctx = &gw;
    defer gw.deinit();

    try std.testing.expectError(error.Disconnected, gw.runOnce());
    try std.testing.expectEqual(@as(?u16, 4008), gw.last_close_code);
    try std.testing.expectEqualStrings("sess-1", gw.session_id.?);
    try std.testing.expectEqual(@as(?i64, 2), gw.committed_seq);
    try std.testing.expect(gw.rate_limit_wait);

    try std.testing.expectError(error.Disconnected, gw.runOnce());
    try std.testing.expectEqualStrings("sess-1", gw.session_id.?);
    try std.testing.expectEqual(@as(?i64, 2), gw.committed_seq);
    try std.testing.expect(state.saw_resume.load(.acquire));
    try std.testing.expect(state.resume_has_session.load(.acquire));
    try std.testing.expect(state.resume_has_seq.load(.acquire));
}

test "close 4008 waits longer than the normal reconnect backoff" {
    const io = std.testing.io;
    var state: ResumeMock = .{
        .io = io,
        .server = undefined,
        .scenario = .reconnect_then_resume,
        .close_code = 4008,
    };
    const port = try startResumeMock(&state);
    defer state.server.deinit(io);
    const thread = try std.Thread.spawn(.{}, resumeMockServe, .{&state});
    defer stopResumeMock(&state, thread);

    var http: std.http.Client = .{ .allocator = std.testing.allocator, .io = io };
    defer http.deinit();
    var base_buf: [64]u8 = undefined;
    const api_base = try std.fmt.bufPrint(&base_buf, "http://127.0.0.1:{d}", .{port});
    var tokens: token.Manager = .{
        .allocator = std.testing.allocator,
        .io = io,
        .http = &http,
        .api_base = api_base,
        .credentials = .{ .app_id = "app", .client_secret = "secretsecretsecretsecretsecr" },
    };
    defer tokens.deinit();
    var gw: Gateway = undefined;
    startCloseGateway(&state, &gw, &tokens, &http, api_base);
    defer gw.deinit();

    var capture: RunCapture = .{ .gw = &gw };
    const run_thread = try std.Thread.spawn(.{}, RunCapture.run, .{&capture});
    var joined = false;
    defer {
        gw.stop();
        if (!joined) run_thread.join();
    }

    var spins: u32 = 0;
    while (gw.last_backoff_ms.load(.acquire) == 0) : (spins += 1) {
        if (spins > 400) return error.Timeout;
        try io.sleep(.fromMilliseconds(10), .awake);
    }
    const waited = gw.last_backoff_ms.load(.acquire);
    try std.testing.expectEqual(@as(?u16, 4008), gw.last_close_code);
    try std.testing.expectEqualStrings("sess-1", gw.session_id.?);
    try std.testing.expectEqual(rateLimitDelayMs(1), waited);
    try std.testing.expect(waited > reconnectDelayMs(1, 0));
    try std.testing.expect(waited > reconnectDelayMs(1, 5));
    gw.commitSeq(1);
    try std.testing.expectEqual(@as(?i64, 1), gw.committed_seq);
    try waitWsHits(&state, 2);
    spins = 0;
    while (!state.saw_resume.load(.acquire)) : (spins += 1) {
        if (spins > 400) return error.Timeout;
        try io.sleep(.fromMilliseconds(10), .awake);
    }
    try std.testing.expect(state.resume_has_session.load(.acquire));
    try std.testing.expect(state.resume_has_seq.load(.acquire));
    gw.stop();
    run_thread.join();
    joined = true;
    try std.testing.expect(capture.err == null);
}

test "close 4006 identifies on the next connection" {
    const io = std.testing.io;
    var state: ResumeMock = .{
        .io = io,
        .server = undefined,
        .scenario = .reconnect_then_resume,
        .close_code = 4006,
    };
    const port = try startResumeMock(&state);
    defer state.server.deinit(io);
    const thread = try std.Thread.spawn(.{}, resumeMockServe, .{&state});
    defer stopResumeMock(&state, thread);

    var http: std.http.Client = .{ .allocator = std.testing.allocator, .io = io };
    defer http.deinit();
    var base_buf: [64]u8 = undefined;
    const api_base = try std.fmt.bufPrint(&base_buf, "http://127.0.0.1:{d}", .{port});
    var tokens: token.Manager = .{
        .allocator = std.testing.allocator,
        .io = io,
        .http = &http,
        .api_base = api_base,
        .credentials = .{ .app_id = "app", .client_secret = "secretsecretsecretsecretsecr" },
    };
    defer tokens.deinit();
    var gw: Gateway = undefined;
    startCloseGateway(&state, &gw, &tokens, &http, api_base);
    defer gw.deinit();

    try std.testing.expectError(error.Disconnected, gw.runOnce());
    try std.testing.expectEqual(@as(?u16, 4006), gw.last_close_code);
    try std.testing.expect(gw.session_id == null);

    state.saw_identify.store(false, .release);
    try std.testing.expectError(error.Disconnected, gw.runOnce());
    try std.testing.expect(state.saw_identify.load(.acquire));
    try std.testing.expect(!state.saw_resume.load(.acquire));
}

test "close 4007 drops the session" {
    const io = std.testing.io;
    var state: ResumeMock = .{
        .io = io,
        .server = undefined,
        .scenario = .reconnect_then_resume,
        .close_code = 4007,
    };
    const port = try startResumeMock(&state);
    defer state.server.deinit(io);
    const thread = try std.Thread.spawn(.{}, resumeMockServe, .{&state});
    defer stopResumeMock(&state, thread);

    var http: std.http.Client = .{ .allocator = std.testing.allocator, .io = io };
    defer http.deinit();
    var base_buf: [64]u8 = undefined;
    const api_base = try std.fmt.bufPrint(&base_buf, "http://127.0.0.1:{d}", .{port});
    var tokens: token.Manager = .{
        .allocator = std.testing.allocator,
        .io = io,
        .http = &http,
        .api_base = api_base,
        .credentials = .{ .app_id = "app", .client_secret = "secretsecretsecretsecretsecr" },
    };
    defer tokens.deinit();
    var gw: Gateway = undefined;
    startCloseGateway(&state, &gw, &tokens, &http, api_base);
    defer gw.deinit();

    try std.testing.expectError(error.Disconnected, gw.runOnce());
    try std.testing.expectEqual(@as(?u16, 4007), gw.last_close_code);
    try std.testing.expect(gw.session_id == null);
}

test "close 4914 and 4001 do not blindly retry" {
    const io = std.testing.io;
    var state: ResumeMock = .{
        .io = io,
        .server = undefined,
        .scenario = .reconnect_then_resume,
        .close_code = 4914,
    };
    const port = try startResumeMock(&state);
    defer state.server.deinit(io);
    const thread = try std.Thread.spawn(.{}, resumeMockServe, .{&state});
    defer stopResumeMock(&state, thread);

    var http: std.http.Client = .{ .allocator = std.testing.allocator, .io = io };
    defer http.deinit();
    var base_buf: [64]u8 = undefined;
    const api_base = try std.fmt.bufPrint(&base_buf, "http://127.0.0.1:{d}", .{port});
    var tokens: token.Manager = .{
        .allocator = std.testing.allocator,
        .io = io,
        .http = &http,
        .api_base = api_base,
        .credentials = .{ .app_id = "app", .client_secret = "secretsecretsecretsecretsecr" },
    };
    defer tokens.deinit();
    var gw: Gateway = undefined;
    startCloseGateway(&state, &gw, &tokens, &http, api_base);
    defer gw.deinit();

    try std.testing.expectError(error.GatewayStopped, gw.run());
    try std.testing.expectEqual(@as(?u16, 4914), gw.last_close_code);
    try std.testing.expectEqual(@as(u32, 1), state.ws_hits.load(.acquire));

    state.close_code = 4001;
    state.ws_hits.store(0, .release);
    var gw_fatal: Gateway = undefined;
    startCloseGateway(&state, &gw_fatal, &tokens, &http, api_base);
    defer gw_fatal.deinit();
    try std.testing.expectError(error.GatewayFatal, gw_fatal.run());
    try std.testing.expectEqual(@as(?u16, 4001), gw_fatal.last_close_code);
    try std.testing.expectEqual(@as(u32, 1), state.ws_hits.load(.acquire));
}

test "reconnect delay uses the configured base and caps" {
    try std.testing.expectEqual(@as(u32, 1000), reconnectDelayMs(1000, 0));
    try std.testing.expectEqual(@as(u32, 2000), reconnectDelayMs(1000, 1));
    try std.testing.expectEqual(@as(u32, 4000), reconnectDelayMs(1000, 2));
    try std.testing.expectEqual(@as(u32, 32000), reconnectDelayMs(1000, 5));
    try std.testing.expectEqual(@as(u32, 32000), reconnectDelayMs(1000, 9));
    try std.testing.expectEqual(@as(u32, 40), reconnectDelayMs(40, 0));
    try std.testing.expectEqual(@as(u32, 0), reconnectDelayMs(0, 3));
}

test "close 4008 delay is longer than the capped reconnect backoff" {
    try std.testing.expectEqual(@as(u32, 64000), rateLimitDelayMs(1000));
    try std.testing.expect(rateLimitDelayMs(1000) > reconnectDelayMs(1000, 0));
    try std.testing.expect(rateLimitDelayMs(1000) > reconnectDelayMs(1000, 9));
    try std.testing.expectEqual(@as(u32, 64), rateLimitDelayMs(1));
    try std.testing.expect(rateLimitDelayMs(1) > reconnectDelayMs(1, 5));
    try std.testing.expectEqual(@as(u32, 0), rateLimitDelayMs(0));
}

test "GET /gateway pacing waits the remaining fetch interval" {
    try std.testing.expectEqual(@as(u32, 2), gateway_fetch_per_minute);
    try std.testing.expectEqual(@as(u32, 32_000), default_gateway_fetch_min_interval_ms);
    try std.testing.expect(default_gateway_fetch_min_interval_ms > 30_000);
    try std.testing.expect(@as(u64, default_gateway_fetch_min_interval_ms) * 2 > 60_000);

    try std.testing.expectEqual(@as(u32, 32_000), remainingFetchIntervalMs(32_000, 0));
    try std.testing.expectEqual(@as(u32, 1_000), remainingFetchIntervalMs(32_000, 31_000));
    try std.testing.expectEqual(@as(u32, 0), remainingFetchIntervalMs(32_000, 32_000));
    try std.testing.expectEqual(@as(u32, 0), remainingFetchIntervalMs(32_000, 32_001));

    try std.testing.expectEqual(@as(u32, 32_000), pacedReconnectDelayMs(1000, 0, 32_000, 0));
    try std.testing.expectEqual(@as(u32, 32_000), pacedReconnectDelayMs(1000, 1, 32_000, 0));
    try std.testing.expectEqual(@as(u32, 32_000), pacedReconnectDelayMs(1000, 5, 32_000, 0));
    try std.testing.expectEqual(@as(u32, 1_000), pacedReconnectDelayMs(1000, 0, 32_000, 32_001));
    try std.testing.expectEqual(@as(u32, 2_000), pacedReconnectDelayMs(1000, 1, 32_000, 32_001));
    try std.testing.expectEqual(@as(u32, 32_000), pacedReconnectDelayMs(1000, 5, 32_000, 32_001));
    try std.testing.expectEqual(@as(u32, 1_000), pacedReconnectDelayMs(1000, 0, 0, 0));

    try std.testing.expectEqual(@as(u32, 64_000), pacedRateLimitDelayMs(1000, 32_000, 0));
    try std.testing.expect(pacedRateLimitDelayMs(1000, 32_000, 0) > pacedReconnectDelayMs(1000, 5, 32_000, 0));
    try std.testing.expectEqual(@as(u32, 64_000), pacedRateLimitDelayMs(1000, 32_000, 32_001));
    try std.testing.expectEqual(@as(u32, 64_000), pacedRateLimitDelayMs(1, 32_000, 0));
    try std.testing.expect(pacedRateLimitDelayMs(1, 32_000, 0) > pacedReconnectDelayMs(1, 5, 32_000, 0));
    try std.testing.expect(pacedRateLimitDelayMs(1, 32_000, 0) >= remainingFetchIntervalMs(32_000, 0));
    try std.testing.expectEqual(@as(u32, 64), pacedRateLimitDelayMs(1, 0, 0));
    try std.testing.expectEqual(@as(u32, 64), pacedRateLimitDelayMs(1, 32_000, 32_001));

    const minute_ms: u64 = 60_000;
    const first: u64 = 0;
    const second = first + pacedReconnectDelayMs(1000, 0, default_gateway_fetch_min_interval_ms, 0);
    const third = second + pacedReconnectDelayMs(1000, 1, default_gateway_fetch_min_interval_ms, 0);
    try std.testing.expect(second - first >= default_gateway_fetch_min_interval_ms);
    try std.testing.expect(third - second >= default_gateway_fetch_min_interval_ms);
    try std.testing.expect(second <= minute_ms);
    try std.testing.expect(third > minute_ms);
    var fetches_in_closed_minute: u32 = 0;
    if (first <= minute_ms) fetches_in_closed_minute += 1;
    if (second <= minute_ms) fetches_in_closed_minute += 1;
    if (third <= minute_ms) fetches_in_closed_minute += 1;
    try std.testing.expectEqual(@as(u32, 2), fetches_in_closed_minute);
}

const RunCapture = struct {
    gw: *Gateway,
    err: ?anyerror = null,

    fn run(self: *RunCapture) void {
        self.gw.run() catch |err| {
            self.err = err;
        };
    }
};

fn waitWsHits(state: *ResumeMock, min_hits: u32) !void {
    var spins: u32 = 0;
    while (state.ws_hits.load(.acquire) < min_hits) : (spins += 1) {
        if (spins > 400) return error.Timeout;
        try state.io.sleep(.fromMilliseconds(10), .awake);
    }
}

test "transient disconnects retry past the old process budget" {
    const io = std.testing.io;
    var state: ResumeMock = .{
        .io = io,
        .server = undefined,
        .scenario = .reconnect_then_resume,
    };
    const port = try startResumeMock(&state);
    defer state.server.deinit(io);
    const thread = try std.Thread.spawn(.{}, resumeMockServe, .{&state});
    defer stopResumeMock(&state, thread);

    var http: std.http.Client = .{ .allocator = std.testing.allocator, .io = io };
    defer http.deinit();
    var base_buf: [64]u8 = undefined;
    const api_base = try std.fmt.bufPrint(&base_buf, "http://127.0.0.1:{d}", .{port});
    var tokens: token.Manager = .{
        .allocator = std.testing.allocator,
        .io = io,
        .http = &http,
        .api_base = api_base,
        .credentials = .{ .app_id = "app", .client_secret = "secretsecretsecretsecretsecr" },
    };
    defer tokens.deinit();

    var gw: Gateway = .{
        .allocator = std.testing.allocator,
        .io = io,
        .http = &http,
        .tokens = &tokens,
        .api_base = api_base,
        .options = .{
            .reconnect_backoff_ms = 1,
            .gateway_fetch_min_interval_ms = 0,
        },
    };
    defer gw.deinit();

    var capture: RunCapture = .{ .gw = &gw };
    const run_thread = try std.Thread.spawn(.{}, RunCapture.run, .{&capture});
    var joined = false;
    defer {
        gw.stop();
        if (!joined) run_thread.join();
    }

    try waitWsHits(&state, 10);
    gw.stop();
    run_thread.join();
    joined = true;
    try std.testing.expect(capture.err == null);
    try std.testing.expect(state.ws_hits.load(.acquire) >= 10);
}

test "healthy session resets the reconnect budget" {
    const io = std.testing.io;
    var state: ResumeMock = .{
        .io = io,
        .server = undefined,
        .scenario = .drop_before_ready,
        .drop_count = 3,
    };
    const port = try startResumeMock(&state);
    defer state.server.deinit(io);
    const thread = try std.Thread.spawn(.{}, resumeMockServe, .{&state});
    defer stopResumeMock(&state, thread);

    var http: std.http.Client = .{ .allocator = std.testing.allocator, .io = io };
    defer http.deinit();
    var base_buf: [64]u8 = undefined;
    const api_base = try std.fmt.bufPrint(&base_buf, "http://127.0.0.1:{d}", .{port});
    var tokens: token.Manager = .{
        .allocator = std.testing.allocator,
        .io = io,
        .http = &http,
        .api_base = api_base,
        .credentials = .{ .app_id = "app", .client_secret = "secretsecretsecretsecretsecr" },
    };
    defer tokens.deinit();

    var gw: Gateway = .{
        .allocator = std.testing.allocator,
        .io = io,
        .http = &http,
        .tokens = &tokens,
        .api_base = api_base,
        .options = .{
            .reconnect_backoff_ms = 8,
            .gateway_fetch_min_interval_ms = 0,
        },
    };
    defer gw.deinit();

    var capture: RunCapture = .{ .gw = &gw };
    const run_thread = try std.Thread.spawn(.{}, RunCapture.run, .{&capture});
    var joined = false;
    defer {
        gw.stop();
        if (!joined) run_thread.join();
    }

    try waitWsHits(&state, 4);
    var spins: u32 = 0;
    while (gw.max_backoff_ms.load(.acquire) < 32 or gw.last_backoff_ms.load(.acquire) != 8) : (spins += 1) {
        if (spins > 400) return error.Timeout;
        try io.sleep(.fromMilliseconds(10), .awake);
    }
    try std.testing.expectEqual(@as(u32, 32), gw.max_backoff_ms.load(.acquire));
    try std.testing.expectEqual(@as(u32, 8), gw.last_backoff_ms.load(.acquire));
    gw.stop();
    run_thread.join();
    joined = true;
    try std.testing.expect(capture.err == null);
}

test "heartbeat ack marks the outstanding heartbeat" {
    var gw = testGateway();
    defer gw.deinit();
    gw.heartbeat_acked.store(false, .release);
    try gw.handlePayload(null, "{\"op\":11}");
    try std.testing.expect(gw.heartbeat_acked.load(.acquire));
}

fn waitHeartbeat(state: *ResumeMock) !void {
    var spins: u32 = 0;
    while (!state.saw_heartbeat.load(.acquire)) : (spins += 1) {
        if (spins > 400) return error.Timeout;
        try state.io.sleep(.fromMilliseconds(10), .awake);
    }
}

fn startHoldGateway(
    state: *ResumeMock,
    gw: *Gateway,
    tokens: *token.Manager,
    http: *std.http.Client,
    api_base: []const u8,
    handler: ?Handler,
    handler_ctx: ?*anyopaque,
) void {
    gw.* = .{
        .allocator = std.testing.allocator,
        .io = state.io,
        .http = http,
        .tokens = tokens,
        .api_base = api_base,
        .options = .{
            .reconnect_backoff_ms = 1,
            .gateway_fetch_min_interval_ms = 0,
            .handler = handler,
            .handler_ctx = handler_ctx,
        },
    };
}

test "unacked heartbeat closes the socket when the next one is due" {
    const io = std.testing.io;
    var state: ResumeMock = .{
        .io = io,
        .server = undefined,
        .scenario = .hold,
        .ack_heartbeats = false,
        .heartbeat_interval_ms = 40,
    };
    const port = try startResumeMock(&state);
    defer state.server.deinit(io);
    const thread = try std.Thread.spawn(.{}, resumeMockServe, .{&state});
    defer stopResumeMock(&state, thread);

    var http: std.http.Client = .{ .allocator = std.testing.allocator, .io = io };
    defer http.deinit();
    var base_buf: [64]u8 = undefined;
    const api_base = try std.fmt.bufPrint(&base_buf, "http://127.0.0.1:{d}", .{port});
    var tokens: token.Manager = .{
        .allocator = std.testing.allocator,
        .io = io,
        .http = &http,
        .api_base = api_base,
        .credentials = .{ .app_id = "app", .client_secret = "secretsecretsecretsecretsecr" },
    };
    defer tokens.deinit();
    var gw: Gateway = undefined;
    startHoldGateway(&state, &gw, &tokens, &http, api_base, null, null);
    defer gw.deinit();

    try std.testing.expectError(error.HeartbeatTimeout, gw.runOnce());
    try std.testing.expectEqualStrings("sess-1", gw.session_id.?);
    try std.testing.expect(state.saw_heartbeat.load(.acquire));
}

test "heartbeat timeout reconnect prefers resume" {
    const io = std.testing.io;
    var state: ResumeMock = .{
        .io = io,
        .server = undefined,
        .scenario = .hold,
        .ack_heartbeats = false,
        .heartbeat_interval_ms = 40,
    };
    const port = try startResumeMock(&state);
    defer state.server.deinit(io);
    const thread = try std.Thread.spawn(.{}, resumeMockServe, .{&state});
    defer stopResumeMock(&state, thread);

    var http: std.http.Client = .{ .allocator = std.testing.allocator, .io = io };
    defer http.deinit();
    var base_buf: [64]u8 = undefined;
    const api_base = try std.fmt.bufPrint(&base_buf, "http://127.0.0.1:{d}", .{port});
    var tokens: token.Manager = .{
        .allocator = std.testing.allocator,
        .io = io,
        .http = &http,
        .api_base = api_base,
        .credentials = .{ .app_id = "app", .client_secret = "secretsecretsecretsecretsecr" },
    };
    defer tokens.deinit();
    var gw: Gateway = undefined;
    startHoldGateway(&state, &gw, &tokens, &http, api_base, null, null);
    defer gw.deinit();

    var capture: RunCapture = .{ .gw = &gw };
    const run_thread = try std.Thread.spawn(.{}, RunCapture.run, .{&capture});
    var joined = false;
    defer {
        gw.stop();
        if (!joined) run_thread.join();
    }

    try waitHeartbeat(&state);
    gw.commitSeq(1);
    try waitWsHits(&state, 2);
    var spins: u32 = 0;
    while (!state.saw_resume.load(.acquire)) : (spins += 1) {
        if (spins > 400) return error.Timeout;
        try io.sleep(.fromMilliseconds(10), .awake);
    }
    try std.testing.expect(state.resume_has_session.load(.acquire));
    try std.testing.expect(state.resume_has_seq.load(.acquire));
    gw.stop();
    run_thread.join();
    joined = true;
    try std.testing.expect(capture.err == null);
}

test "acked heartbeats keep the session" {
    const io = std.testing.io;
    var state: ResumeMock = .{
        .io = io,
        .server = undefined,
        .scenario = .hold,
        .ack_heartbeats = true,
        .heartbeat_interval_ms = 40,
    };
    const port = try startResumeMock(&state);
    defer state.server.deinit(io);
    const thread = try std.Thread.spawn(.{}, resumeMockServe, .{&state});
    defer stopResumeMock(&state, thread);

    var http: std.http.Client = .{ .allocator = std.testing.allocator, .io = io };
    defer http.deinit();
    var base_buf: [64]u8 = undefined;
    const api_base = try std.fmt.bufPrint(&base_buf, "http://127.0.0.1:{d}", .{port});
    var tokens: token.Manager = .{
        .allocator = std.testing.allocator,
        .io = io,
        .http = &http,
        .api_base = api_base,
        .credentials = .{ .app_id = "app", .client_secret = "secretsecretsecretsecretsecr" },
    };
    defer tokens.deinit();
    var gw: Gateway = undefined;
    startHoldGateway(&state, &gw, &tokens, &http, api_base, null, null);
    defer gw.deinit();

    var capture: RunCapture = .{ .gw = &gw };
    const run_thread = try std.Thread.spawn(.{}, RunCapture.run, .{&capture});
    var joined = false;
    defer {
        gw.stop();
        if (!joined) run_thread.join();
    }

    try waitHeartbeat(&state);
    try io.sleep(.fromMilliseconds(150), .awake);
    try std.testing.expectEqual(@as(u32, 1), state.ws_hits.load(.acquire));
    gw.stop();
    run_thread.join();
    joined = true;
    try std.testing.expect(capture.err == null);
}

const SlowHandler = struct {
    io: std.Io,
    started: std.atomic.Value(bool) = .init(false),
    finished: std.atomic.Value(bool) = .init(false),

    fn onEvent(ctx: ?*anyopaque, parsed: *event.ParsedEvent) void {
        _ = parsed;
        const self: *SlowHandler = @ptrCast(@alignCast(ctx.?));
        self.started.store(true, .release);
        self.io.sleep(.fromMilliseconds(250), .awake) catch {};
        self.finished.store(true, .release);
    }
};

test "slow event handler does not cause a false heartbeat timeout" {
    const io = std.testing.io;
    var state: ResumeMock = .{
        .io = io,
        .server = undefined,
        .scenario = .hold,
        .ack_heartbeats = true,
        .send_dispatch = true,
        .heartbeat_interval_ms = 40,
    };
    const port = try startResumeMock(&state);
    defer state.server.deinit(io);
    const thread = try std.Thread.spawn(.{}, resumeMockServe, .{&state});
    defer stopResumeMock(&state, thread);

    var http: std.http.Client = .{ .allocator = std.testing.allocator, .io = io };
    defer http.deinit();
    var base_buf: [64]u8 = undefined;
    const api_base = try std.fmt.bufPrint(&base_buf, "http://127.0.0.1:{d}", .{port});
    var tokens: token.Manager = .{
        .allocator = std.testing.allocator,
        .io = io,
        .http = &http,
        .api_base = api_base,
        .credentials = .{ .app_id = "app", .client_secret = "secretsecretsecretsecretsecr" },
    };
    defer tokens.deinit();

    var handler: SlowHandler = .{ .io = io };
    var gw: Gateway = undefined;
    startHoldGateway(&state, &gw, &tokens, &http, api_base, SlowHandler.onEvent, &handler);
    defer gw.deinit();

    var capture: RunCapture = .{ .gw = &gw };
    const run_thread = try std.Thread.spawn(.{}, RunCapture.run, .{&capture});
    var joined = false;
    defer {
        gw.stop();
        if (!joined) run_thread.join();
    }

    var spins: u32 = 0;
    while (!handler.finished.load(.acquire)) : (spins += 1) {
        if (spins > 400) return error.Timeout;
        try io.sleep(.fromMilliseconds(10), .awake);
    }
    try std.testing.expect(handler.started.load(.acquire));
    try std.testing.expectEqual(@as(u32, 1), state.ws_hits.load(.acquire));
    gw.stop();
    run_thread.join();
    joined = true;
    try std.testing.expect(capture.err == null);
}

const BurstHandler = struct {
    io: std.Io,
    gw: *Gateway,
    started: std.atomic.Value(bool) = .init(false),

    fn onEvent(ctx: ?*anyopaque, parsed: *event.ParsedEvent) void {
        _ = parsed;
        const self: *BurstHandler = @ptrCast(@alignCast(ctx.?));
        if (!self.started.swap(true, .acq_rel)) self.gw.commitSeq(1);
        self.io.sleep(.fromMilliseconds(250), .awake) catch {};
    }
};

test "dispatch backlog reconnects without exceeding queue capacity" {
    const io = std.testing.io;
    var state: ResumeMock = .{
        .io = io,
        .server = undefined,
        .scenario = .hold,
        .ack_heartbeats = true,
        .dispatch_burst = 40,
        .heartbeat_interval_ms = 200,
    };
    const port = try startResumeMock(&state);
    defer state.server.deinit(io);
    const thread = try std.Thread.spawn(.{}, resumeMockServe, .{&state});
    defer stopResumeMock(&state, thread);

    var http: std.http.Client = .{ .allocator = std.testing.allocator, .io = io };
    defer http.deinit();
    var base_buf: [64]u8 = undefined;
    const api_base = try std.fmt.bufPrint(&base_buf, "http://127.0.0.1:{d}", .{port});
    var tokens: token.Manager = .{
        .allocator = std.testing.allocator,
        .io = io,
        .http = &http,
        .api_base = api_base,
        .credentials = .{ .app_id = "app", .client_secret = "secretsecretsecretsecretsecr" },
    };
    defer tokens.deinit();

    var gw: Gateway = undefined;
    var handler: BurstHandler = .{ .io = io, .gw = &gw };
    startHoldGateway(&state, &gw, &tokens, &http, api_base, BurstHandler.onEvent, &handler);
    defer gw.deinit();

    var capture: RunCapture = .{ .gw = &gw };
    const run_thread = try std.Thread.spawn(.{}, RunCapture.run, .{&capture});
    var joined = false;
    defer {
        gw.stop();
        if (!joined) run_thread.join();
    }

    var spins: u32 = 0;
    while (!handler.started.load(.acquire)) : (spins += 1) {
        if (spins > 400) return error.Timeout;
        try io.sleep(.fromMilliseconds(10), .awake);
    }
    try waitWsHits(&state, 2);
    try std.testing.expect(gw.dispatch_queue_high_water.load(.acquire) <= dispatch_queue_capacity);
    try std.testing.expectEqual(dispatch_queue_capacity, gw.dispatch_queue_high_water.load(.acquire));
    spins = 0;
    while (!state.saw_resume.load(.acquire)) : (spins += 1) {
        if (spins > 400) return error.Timeout;
        try io.sleep(.fromMilliseconds(10), .awake);
    }
    try std.testing.expect(state.resume_has_session.load(.acquire));
    try std.testing.expect(state.resume_has_seq.load(.acquire));
    gw.stop();
    run_thread.join();
    joined = true;
    try std.testing.expect(capture.err == null);
}

fn waitGatewayHits(state: *ResumeMock, min_hits: u32) !void {
    var spins: u32 = 0;
    while (state.gateway_hits.load(.acquire) < min_hits) : (spins += 1) {
        if (spins > 400) return error.Timeout;
        try state.io.sleep(.fromMilliseconds(10), .awake);
    }
}

test "reconnect delay paces GET /gateway fetches" {
    const io = std.testing.io;
    var state: ResumeMock = .{
        .io = io,
        .server = undefined,
        .scenario = .drop_before_ready,
        .drop_count = 100,
    };
    const port = try startResumeMock(&state);
    defer state.server.deinit(io);
    const thread = try std.Thread.spawn(.{}, resumeMockServe, .{&state});
    defer stopResumeMock(&state, thread);

    var http: std.http.Client = .{ .allocator = std.testing.allocator, .io = io };
    defer http.deinit();
    var base_buf: [64]u8 = undefined;
    const api_base = try std.fmt.bufPrint(&base_buf, "http://127.0.0.1:{d}", .{port});
    var tokens: token.Manager = .{
        .allocator = std.testing.allocator,
        .io = io,
        .http = &http,
        .api_base = api_base,
        .credentials = .{ .app_id = "app", .client_secret = "secretsecretsecretsecretsecr" },
    };
    defer tokens.deinit();

    var gw: Gateway = .{
        .allocator = std.testing.allocator,
        .io = io,
        .http = &http,
        .tokens = &tokens,
        .api_base = api_base,
        .options = .{
            .reconnect_backoff_ms = 1,
            .gateway_fetch_min_interval_ms = 40,
        },
    };
    defer gw.deinit();

    var capture: RunCapture = .{ .gw = &gw };
    const run_thread = try std.Thread.spawn(.{}, RunCapture.run, .{&capture});
    var joined = false;
    defer {
        gw.stop();
        if (!joined) run_thread.join();
    }

    try waitGatewayHits(&state, 3);
    const paced_delay = gw.last_backoff_ms.load(.acquire);
    try std.testing.expect(paced_delay > 1);
    try std.testing.expect(paced_delay <= 40);
    gw.stop();
    run_thread.join();
    joined = true;
    try std.testing.expect(capture.err == null);
    try std.testing.expect(state.gateway_hits.load(.acquire) >= 3);
}

test "GET /gateway 429 retries after the paced reconnect delay" {
    const io = std.testing.io;
    var state: ResumeMock = .{
        .io = io,
        .server = undefined,
        .scenario = .hold,
        .gateway_fail_remaining = .init(2),
    };
    const port = try startResumeMock(&state);
    defer state.server.deinit(io);
    const thread = try std.Thread.spawn(.{}, resumeMockServe, .{&state});
    defer stopResumeMock(&state, thread);

    var http: std.http.Client = .{ .allocator = std.testing.allocator, .io = io };
    defer http.deinit();
    var base_buf: [64]u8 = undefined;
    const api_base = try std.fmt.bufPrint(&base_buf, "http://127.0.0.1:{d}", .{port});
    var tokens: token.Manager = .{
        .allocator = std.testing.allocator,
        .io = io,
        .http = &http,
        .api_base = api_base,
        .credentials = .{ .app_id = "app", .client_secret = "secretsecretsecretsecretsecr" },
    };
    defer tokens.deinit();

    var gw: Gateway = .{
        .allocator = std.testing.allocator,
        .io = io,
        .http = &http,
        .tokens = &tokens,
        .api_base = api_base,
        .options = .{
            .reconnect_backoff_ms = 1,
            .gateway_fetch_min_interval_ms = 40,
        },
    };
    defer gw.deinit();

    try std.testing.expectError(error.GatewayRateLimited, gw.runOnce());
    try std.testing.expectEqual(@as(u32, 1), state.gateway_hits.load(.acquire));
    try std.testing.expectEqual(@as(u32, 0), state.ws_hits.load(.acquire));

    var capture: RunCapture = .{ .gw = &gw };
    const run_thread = try std.Thread.spawn(.{}, RunCapture.run, .{&capture});
    var joined = false;
    defer {
        gw.stop();
        if (!joined) run_thread.join();
    }

    try waitWsHits(&state, 1);
    try std.testing.expect(state.gateway_hits.load(.acquire) >= 3);
    try std.testing.expect(gw.last_backoff_ms.load(.acquire) > 1);
    gw.stop();
    run_thread.join();
    joined = true;
    try std.testing.expect(capture.err == null);
}

test "invalid GET /gateway body retries after the paced reconnect delay" {
    const io = std.testing.io;
    var state: ResumeMock = .{
        .io = io,
        .server = undefined,
        .scenario = .hold,
        .gateway_invalid_remaining = .init(2),
    };
    const port = try startResumeMock(&state);
    defer state.server.deinit(io);
    const thread = try std.Thread.spawn(.{}, resumeMockServe, .{&state});
    defer stopResumeMock(&state, thread);

    var http: std.http.Client = .{ .allocator = std.testing.allocator, .io = io };
    defer http.deinit();
    var base_buf: [64]u8 = undefined;
    const api_base = try std.fmt.bufPrint(&base_buf, "http://127.0.0.1:{d}", .{port});
    var tokens: token.Manager = .{
        .allocator = std.testing.allocator,
        .io = io,
        .http = &http,
        .api_base = api_base,
        .credentials = .{ .app_id = "app", .client_secret = "secretsecretsecretsecretsecr" },
    };
    defer tokens.deinit();

    var gw: Gateway = .{
        .allocator = std.testing.allocator,
        .io = io,
        .http = &http,
        .tokens = &tokens,
        .api_base = api_base,
        .options = .{
            .reconnect_backoff_ms = 1,
            .gateway_fetch_min_interval_ms = 40,
        },
    };
    defer gw.deinit();

    try std.testing.expectError(error.InvalidGatewayResponse, gw.runOnce());
    try std.testing.expectEqual(@as(u32, 1), state.gateway_hits.load(.acquire));
    try std.testing.expectEqual(@as(u32, 0), state.ws_hits.load(.acquire));

    var capture: RunCapture = .{ .gw = &gw };
    const run_thread = try std.Thread.spawn(.{}, RunCapture.run, .{&capture});
    var joined = false;
    defer {
        gw.stop();
        if (!joined) run_thread.join();
    }

    try waitWsHits(&state, 1);
    try std.testing.expect(state.gateway_hits.load(.acquire) >= 3);
    try std.testing.expect(gw.last_backoff_ms.load(.acquire) > 1);
    gw.stop();
    run_thread.join();
    joined = true;
    try std.testing.expect(capture.err == null);
}

test "stop during paced GET /gateway delay ends reconnect" {
    const io = std.testing.io;
    var state: ResumeMock = .{
        .io = io,
        .server = undefined,
        .scenario = .drop_before_ready,
        .drop_count = 100,
    };
    const port = try startResumeMock(&state);
    defer state.server.deinit(io);
    const thread = try std.Thread.spawn(.{}, resumeMockServe, .{&state});
    defer stopResumeMock(&state, thread);

    var http: std.http.Client = .{ .allocator = std.testing.allocator, .io = io };
    defer http.deinit();
    var base_buf: [64]u8 = undefined;
    const api_base = try std.fmt.bufPrint(&base_buf, "http://127.0.0.1:{d}", .{port});
    var tokens: token.Manager = .{
        .allocator = std.testing.allocator,
        .io = io,
        .http = &http,
        .api_base = api_base,
        .credentials = .{ .app_id = "app", .client_secret = "secretsecretsecretsecretsecr" },
    };
    defer tokens.deinit();

    var gw: Gateway = .{
        .allocator = std.testing.allocator,
        .io = io,
        .http = &http,
        .tokens = &tokens,
        .api_base = api_base,
        .options = .{
            .reconnect_backoff_ms = 1,
            .gateway_fetch_min_interval_ms = 200,
        },
    };
    defer gw.deinit();

    var capture: RunCapture = .{ .gw = &gw };
    const run_thread = try std.Thread.spawn(.{}, RunCapture.run, .{&capture});
    var joined = false;
    defer {
        gw.stop();
        if (!joined) run_thread.join();
    }

    try waitGatewayHits(&state, 1);
    var spins: u32 = 0;
    while (gw.last_backoff_ms.load(.acquire) == 0) : (spins += 1) {
        if (spins > 400) return error.Timeout;
        try io.sleep(.fromMilliseconds(10), .awake);
    }
    const paced_delay = gw.last_backoff_ms.load(.acquire);
    try std.testing.expect(paced_delay > 1);
    try std.testing.expect(paced_delay <= 200);
    gw.stop();
    run_thread.join();
    joined = true;
    try std.testing.expect(capture.err == null);
    try std.testing.expectEqual(@as(u32, 1), state.gateway_hits.load(.acquire));
}

test "reconnect more than 32s after last GET /gateway uses normal backoff" {
    const io = std.testing.io;
    var state: ResumeMock = .{
        .io = io,
        .server = undefined,
        .scenario = .hold,
        .gateway_fail_remaining = .init(1),
    };
    const port = try startResumeMock(&state);
    defer state.server.deinit(io);
    const thread = try std.Thread.spawn(.{}, resumeMockServe, .{&state});
    defer stopResumeMock(&state, thread);

    var http: std.http.Client = .{ .allocator = std.testing.allocator, .io = io };
    defer http.deinit();
    var base_buf: [64]u8 = undefined;
    const api_base = try std.fmt.bufPrint(&base_buf, "http://127.0.0.1:{d}", .{port});
    var tokens: token.Manager = .{
        .allocator = std.testing.allocator,
        .io = io,
        .http = &http,
        .api_base = api_base,
        .credentials = .{ .app_id = "app", .client_secret = "secretsecretsecretsecretsecr" },
    };
    defer tokens.deinit();

    var gw: Gateway = .{
        .allocator = std.testing.allocator,
        .io = io,
        .http = &http,
        .tokens = &tokens,
        .api_base = api_base,
        .options = .{
            .reconnect_backoff_ms = 1000,
            .gateway_fetch_min_interval_ms = 32_000,
        },
    };
    defer gw.deinit();

    try std.testing.expectError(error.GatewayRateLimited, gw.runOnce());
    try std.testing.expect(gw.last_gateway_fetch != null);
    const last = gw.last_gateway_fetch.?;
    gw.last_gateway_fetch = last.subDuration(.{
        .raw = .fromMilliseconds(33_000),
        .clock = .awake,
    });
    try std.testing.expect(gw.elapsedSinceLastGatewayFetchMs() > 32_000);
    try gw.sleepReconnectBackoff();
    try std.testing.expectEqual(@as(u32, 1000), gw.last_backoff_ms.load(.acquire));
}

test "back-to-back failed GET /gateway fetches stay at least 32s apart" {
    const io = std.testing.io;
    var state: ResumeMock = .{
        .io = io,
        .server = undefined,
        .scenario = .drop_before_ready,
        .drop_count = 100,
    };
    const port = try startResumeMock(&state);
    defer state.server.deinit(io);
    const thread = try std.Thread.spawn(.{}, resumeMockServe, .{&state});
    defer stopResumeMock(&state, thread);

    var http: std.http.Client = .{ .allocator = std.testing.allocator, .io = io };
    defer http.deinit();
    var base_buf: [64]u8 = undefined;
    const api_base = try std.fmt.bufPrint(&base_buf, "http://127.0.0.1:{d}", .{port});
    var tokens: token.Manager = .{
        .allocator = std.testing.allocator,
        .io = io,
        .http = &http,
        .api_base = api_base,
        .credentials = .{ .app_id = "app", .client_secret = "secretsecretsecretsecretsecr" },
    };
    defer tokens.deinit();

    var gw: Gateway = .{
        .allocator = std.testing.allocator,
        .io = io,
        .http = &http,
        .tokens = &tokens,
        .api_base = api_base,
        .options = .{
            .reconnect_backoff_ms = 1000,
            .gateway_fetch_min_interval_ms = 32_000,
        },
    };
    defer gw.deinit();

    var capture: RunCapture = .{ .gw = &gw };
    const run_thread = try std.Thread.spawn(.{}, RunCapture.run, .{&capture});
    var joined = false;
    defer {
        gw.stop();
        if (!joined) run_thread.join();
    }

    try waitGatewayHits(&state, 1);
    var spins: u32 = 0;
    while (gw.last_backoff_ms.load(.acquire) == 0) : (spins += 1) {
        if (spins > 400) return error.Timeout;
        try io.sleep(.fromMilliseconds(10), .awake);
    }
    const paced_delay = gw.last_backoff_ms.load(.acquire);
    try std.testing.expect(paced_delay > 1000);
    try std.testing.expect(paced_delay <= 32_000);
    gw.stop();
    run_thread.join();
    joined = true;
    try std.testing.expect(capture.err == null);
    try std.testing.expectEqual(@as(u32, 1), state.gateway_hits.load(.acquire));
}

test "back-to-back failed GET /gateway fetches keep the min interval" {
    const io = std.testing.io;
    var state: ResumeMock = .{
        .io = io,
        .server = undefined,
        .scenario = .hold,
        .gateway_fail_remaining = .init(3),
    };
    const port = try startResumeMock(&state);
    defer state.server.deinit(io);
    const thread = try std.Thread.spawn(.{}, resumeMockServe, .{&state});
    defer stopResumeMock(&state, thread);

    var http: std.http.Client = .{ .allocator = std.testing.allocator, .io = io };
    defer http.deinit();
    var base_buf: [64]u8 = undefined;
    const api_base = try std.fmt.bufPrint(&base_buf, "http://127.0.0.1:{d}", .{port});
    var tokens: token.Manager = .{
        .allocator = std.testing.allocator,
        .io = io,
        .http = &http,
        .api_base = api_base,
        .credentials = .{ .app_id = "app", .client_secret = "secretsecretsecretsecretsecr" },
    };
    defer tokens.deinit();

    var gw: Gateway = .{
        .allocator = std.testing.allocator,
        .io = io,
        .http = &http,
        .tokens = &tokens,
        .api_base = api_base,
        .options = .{
            .reconnect_backoff_ms = 1,
            .gateway_fetch_min_interval_ms = 40,
        },
    };
    defer gw.deinit();

    var capture: RunCapture = .{ .gw = &gw };
    const run_thread = try std.Thread.spawn(.{}, RunCapture.run, .{&capture});
    var joined = false;
    defer {
        gw.stop();
        if (!joined) run_thread.join();
    }

    try waitGatewayHits(&state, 1);
    const first = std.Io.Clock.awake.now(io);
    try waitGatewayHits(&state, 2);
    const second = std.Io.Clock.awake.now(io);
    try waitGatewayHits(&state, 3);
    const third = std.Io.Clock.awake.now(io);
    try std.testing.expect(first.durationTo(second).toMilliseconds() >= 40);
    try std.testing.expect(second.durationTo(third).toMilliseconds() >= 40);
    gw.stop();
    run_thread.join();
    joined = true;
    try std.testing.expect(capture.err == null);
}
