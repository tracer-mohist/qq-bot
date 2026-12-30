//! Loopback mock of the QQ Bot Gateway WebSocket and REST surface.
//!
//! Live QQ behavior is UNVERIFIED. This server binds only 127.0.0.1 and never
//! contacts QQ hosts.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const net = @import("net.zig");

pub const dummy_token = "e2e-qq-token";
pub const dummy_app_id = "e2e-local-app";
pub const dummy_credential = "local-fixture-credential";

pub const Channel = enum { c2c, group };

pub const Reply = struct {
    channel: Channel,
    target_openid: []u8,
    content: []u8,
    msg_id: []u8,
    msg_seq: i32,
};

pub const Mock = struct {
    allocator: Allocator,
    io: Io,
    server: Io.net.Server,
    thread: ?std.Thread = null,
    stop: std.atomic.Value(bool) = .init(false),
    mutex: Io.Mutex = .init,
    seq: i64 = 0,
    session_id: []const u8 = "e2e-session",
    identified: std.atomic.Value(bool) = .init(false),
    resumed: std.atomic.Value(bool) = .init(false),
    resume_seq: std.atomic.Value(i64) = .init(-1),
    resume_session_ok: std.atomic.Value(bool) = .init(false),
    last_dispatch_seq: std.atomic.Value(i64) = .init(0),
    drop_ws: std.atomic.Value(bool) = .init(false),
    ws_connected: std.atomic.Value(bool) = .init(false),
    ws: ?*std.http.Server.WebSocket = null,
    ws_stream: ?Io.net.Stream = null,
    replies: std.ArrayList(Reply) = .empty,
    seen_auth: std.atomic.Value(bool) = .init(false),
    heartbeat_acks: std.atomic.Value(u32) = .init(0),
    wake_requested: std.atomic.Value(bool) = .init(false),
    workers: std.ArrayList(std.Thread) = .empty,
    serve_error: ?anyerror = null,

    pub fn start(allocator: Allocator, io: Io) !Mock {
        return .{
            .allocator = allocator,
            .io = io,
            .server = try net.listenLoopback(io),
        };
    }

    pub fn port(self: *const Mock) u16 {
        return net.portOf(&self.server);
    }

    pub fn spawn(self: *Mock) !void {
        self.thread = try std.Thread.spawn(.{}, acceptLoop, .{self});
    }

    pub fn deinit(self: *Mock) void {
        self.stop.store(true, .seq_cst);
        self.drop_ws.store(true, .seq_cst);
        if (self.thread) |thread| {
            unblock(self);
            thread.join();
        }
        self.mutex.lockUncancelable(self.io);
        for (self.workers.items) |worker| worker.join();
        self.workers.deinit(self.allocator);
        for (self.replies.items) |reply| {
            self.allocator.free(reply.target_openid);
            self.allocator.free(reply.content);
            self.allocator.free(reply.msg_id);
        }
        self.replies.deinit(self.allocator);
        self.mutex.unlock(self.io);
        self.server.deinit(self.io);
        if (builtin.is_test) {
            if (self.serve_error) |err| {
                std.debug.print("qq mock failed: {s}\n", .{@errorName(err)});
                unreachable;
            }
        }
        self.* = undefined;
    }

    pub fn httpBase(self: *const Mock, allocator: Allocator) ![]u8 {
        return net.httpUrl(allocator, self.port(), "");
    }

    pub fn gatewayWsUrl(self: *const Mock, allocator: Allocator) ![]u8 {
        return net.wsUrl(allocator, self.port(), "/websocket");
    }

    pub fn injectMalformedC2c(self: *Mock, msg_id: []const u8) !void {
        const payload = try std.fmt.allocPrint(self.allocator,
            \\{{"id":"evt-{s}","op":0,"s":{d},"t":"C2C_MESSAGE_CREATE","d":{{}}}}
        , .{ msg_id, self.nextSeq() });
        defer self.allocator.free(payload);
        try self.sendDispatch(payload);
    }

    pub fn injectC2c(self: *Mock, msg_id: []const u8, user_openid: []const u8, content: []const u8) !void {
        const payload = try std.fmt.allocPrint(self.allocator,
            \\{{"id":"evt-{s}","op":0,"s":{d},"t":"C2C_MESSAGE_CREATE","d":{{"id":"{s}","content":"{s}","author":{{"id":"{s}","user_openid":"{s}","username":"","bot":false}},"message_type":0,"message_scene":{{"source":"default","ext":["msg_idx=IDX-{s}"]}}}}}}
        , .{ msg_id, self.nextSeq(), msg_id, content, user_openid, user_openid, msg_id });
        defer self.allocator.free(payload);
        try self.sendDispatch(payload);
    }

    pub fn injectGroupAt(
        self: *Mock,
        msg_id: []const u8,
        group_openid: []const u8,
        member_openid: []const u8,
        content: []const u8,
    ) !void {
        const payload = try std.fmt.allocPrint(self.allocator,
            \\{{"id":"evt-{s}","op":0,"s":{d},"t":"GROUP_AT_MESSAGE_CREATE","d":{{"id":"{s}","content":"{s}","group_openid":"{s}","author":{{"member_openid":"{s}","member_role":"member"}},"message_type":0,"message_scene":{{"ext":["msg_idx=IDX-{s}"]}}}}}}
        , .{ msg_id, self.nextSeq(), msg_id, content, group_openid, member_openid, msg_id });
        defer self.allocator.free(payload);
        try self.sendDispatch(payload);
    }

    pub fn wakeGateway(self: *Mock) !void {
        self.wake_requested.store(true, .seq_cst);
        self.mutex.lockUncancelable(self.io);
        const ws = self.ws;
        self.mutex.unlock(self.io);
        if (ws) |socket| {
            socket.writeMessage(&.{}, .ping) catch |err| {
                if (self.drop_ws.load(.seq_cst) or self.stop.load(.seq_cst) or connectionEnded(err)) return;
                return err;
            };
        }
    }

    pub fn dropWebsocket(self: *Mock) !void {
        self.drop_ws.store(true, .seq_cst);
        self.ws_connected.store(false, .seq_cst);
        self.identified.store(false, .seq_cst);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.ws_stream) |stream| {
            stream.shutdown(self.io, .both) catch |err| {
                if (err == error.SocketUnconnected or connectionEnded(err)) return;
                return err;
            };
        }
    }

    pub fn recordError(self: *Mock, err: anyerror) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.serve_error == null) self.serve_error = err;
    }

    pub fn replyCount(self: *Mock) usize {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.replies.items.len;
    }

    pub fn lastReplyContent(self: *Mock) ?[]const u8 {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.replies.items.len == 0) return null;
        return self.replies.items[self.replies.items.len - 1].content;
    }

    pub fn lastReplySeq(self: *Mock) ?i32 {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.replies.items.len == 0) return null;
        return self.replies.items[self.replies.items.len - 1].msg_seq;
    }

    pub fn replySeqAt(self: *Mock, index: usize) ?i32 {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (index >= self.replies.items.len) return null;
        return self.replies.items[index].msg_seq;
    }

    fn nextSeq(self: *Mock) i64 {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.seq += 1;
        self.last_dispatch_seq.store(self.seq, .seq_cst);
        return self.seq;
    }

    fn sendDispatch(self: *Mock, payload: []const u8) !void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const ws = self.ws orelse return error.WebsocketNotReady;
        try ws.writeMessage(payload, .text);
    }
};

fn connectionEnded(err: anyerror) bool {
    return err == error.EndOfStream or
        err == error.ConnectionResetByPeer or
        err == error.BrokenPipe or
        err == error.HttpConnectionClosing or
        err == error.HttpRequestTruncated;
}

fn unblock(mock: *Mock) void {
    const addr = Io.net.IpAddress.parse(net.loopback_host, mock.port()) catch |err| {
        mock.recordError(err);
        return;
    };
    const stream = addr.connect(mock.io, .{ .mode = .stream }) catch |err| {
        mock.recordError(err);
        return;
    };
    stream.close(mock.io);
}

fn acceptLoop(mock: *Mock) void {
    while (!mock.stop.load(.seq_cst)) {
        const stream = mock.server.accept(mock.io) catch |err| {
            if (!mock.stop.load(.seq_cst)) mock.recordError(err);
            return;
        };
        if (mock.stop.load(.seq_cst)) {
            stream.close(mock.io);
            return;
        }
        const worker = std.Thread.spawn(.{}, handleOwned, .{ mock, stream }) catch |err| {
            stream.close(mock.io);
            mock.recordError(err);
            mock.stop.store(true, .seq_cst);
            return;
        };
        mock.mutex.lockUncancelable(mock.io);
        mock.workers.append(mock.allocator, worker) catch |err| {
            mock.mutex.unlock(mock.io);
            worker.join();
            mock.recordError(err);
            mock.stop.store(true, .seq_cst);
            return;
        };
        mock.mutex.unlock(mock.io);
    }
}

fn handleOwned(mock: *Mock, stream: Io.net.Stream) void {
    defer stream.close(mock.io);
    handleConnection(mock, stream) catch |err| {
        if (mock.stop.load(.seq_cst) or mock.drop_ws.load(.seq_cst) or connectionEnded(err)) return;
        mock.recordError(err);
    };
}

fn handleConnection(mock: *Mock, stream: Io.net.Stream) !void {
    var recv_buffer: [8192]u8 = undefined;
    var send_buffer: [8192]u8 = undefined;
    var reader = stream.reader(mock.io, &recv_buffer);
    var writer = stream.writer(mock.io, &send_buffer);
    var http_server = std.http.Server.init(&reader.interface, &writer.interface);

    while (!mock.stop.load(.seq_cst)) {
        var request = http_server.receiveHead() catch |err| {
            if (connectionEnded(err)) return;
            return err;
        };
        const target = request.head.target;

        switch (request.upgradeRequested()) {
            .websocket => |key| {
                const ws_key = key orelse return error.MissingKey;
                var ws = try request.respondWebSocket(.{ .key = ws_key });
                try ws.flush();
                try serveWebsocket(mock, stream, &ws);
                return;
            },
            else => {},
        }

        if (request.head.method == .POST and std.mem.eql(u8, target, "/app/getAppAccessToken")) {
            const body = try net.readBody(mock.allocator, &request);
            defer mock.allocator.free(body);
            try net.respondJson(&request, .ok, "{\"access_token\":\"e2e-qq-token\",\"expires_in\":\"7200\"}");
            continue;
        }

        if (request.head.method == .GET and (std.mem.eql(u8, target, "/gateway") or std.mem.eql(u8, target, "/gateway/bot"))) {
            if (net.headerValue(&request, "authorization")) |auth| {
                if (std.mem.indexOf(u8, auth, dummy_token) != null) mock.seen_auth.store(true, .seq_cst);
            }
            const body = try std.fmt.allocPrint(mock.allocator, "{{\"url\":\"ws://127.0.0.1:{d}/websocket\",\"shards\":1}}", .{mock.port()});
            defer mock.allocator.free(body);
            try net.respondJson(&request, .ok, body);
            continue;
        }

        if (request.head.method == .POST and std.mem.startsWith(u8, target, "/v2/users/") and std.mem.endsWith(u8, target, "/messages")) {
            try recordReply(mock, &request, .c2c, target, "/v2/users/", "/messages");
            continue;
        }

        if (request.head.method == .POST and std.mem.startsWith(u8, target, "/v2/groups/") and std.mem.endsWith(u8, target, "/messages")) {
            try recordReply(mock, &request, .group, target, "/v2/groups/", "/messages");
            continue;
        }

        const leftover = try net.readBody(mock.allocator, &request);
        mock.allocator.free(leftover);
        try net.respondJson(&request, .not_found, "{\"message\":\"not found\"}");
    }
}

fn recordReply(
    mock: *Mock,
    request: *std.http.Server.Request,
    channel: Channel,
    target: []const u8,
    prefix: []const u8,
    suffix: []const u8,
) !void {
    if (net.headerValue(request, "authorization")) |auth| {
        if (std.mem.indexOf(u8, auth, dummy_token) != null) mock.seen_auth.store(true, .seq_cst);
    }
    const openid = target[prefix.len .. target.len - suffix.len];
    const body = try net.readBody(mock.allocator, request);
    defer mock.allocator.free(body);

    const ReplyBody = struct {
        content: []const u8 = "",
        msg_id: []const u8 = "",
        msg_seq: i32 = 0,
    };
    var parsed = std.json.parseFromSlice(ReplyBody, mock.allocator, body, .{
        .ignore_unknown_fields = true,
    }) catch {
        try net.respondJson(request, .bad_request, "{\"message\":\"invalid reply\"}");
        return;
    };
    defer parsed.deinit();

    mock.mutex.lockUncancelable(mock.io);
    mock.replies.append(mock.allocator, .{
        .channel = channel,
        .target_openid = try mock.allocator.dupe(u8, openid),
        .content = try mock.allocator.dupe(u8, parsed.value.content),
        .msg_id = try mock.allocator.dupe(u8, parsed.value.msg_id),
        .msg_seq = parsed.value.msg_seq,
    }) catch |err| {
        mock.mutex.unlock(mock.io);
        return err;
    };
    mock.mutex.unlock(mock.io);
    try net.respondJson(request, .ok, "{\"id\":\"ROBOT1.0_ok\",\"timestamp\":\"2026-07-21T10:30:00+08:00\"}");
}

fn serveWebsocket(mock: *Mock, stream: Io.net.Stream, ws: *std.http.Server.WebSocket) !void {
    mock.drop_ws.store(false, .seq_cst);
    mock.wake_requested.store(false, .seq_cst);
    mock.mutex.lockUncancelable(mock.io);
    mock.ws = ws;
    mock.ws_stream = stream;
    mock.mutex.unlock(mock.io);
    mock.ws_connected.store(true, .seq_cst);
    defer {
        mock.mutex.lockUncancelable(mock.io);
        if (mock.ws == ws) {
            mock.ws = null;
            mock.ws_stream = null;
        }
        mock.mutex.unlock(mock.io);
        mock.ws_connected.store(false, .seq_cst);
    }

    // Short interval so Gateway.run can join the heartbeat thread after close 4914.
    try ws.writeMessage("{\"op\":10,\"d\":{\"heartbeat_interval\":100}}", .text);

    while (!mock.stop.load(.seq_cst) and !mock.drop_ws.load(.seq_cst)) {
        if (mock.wake_requested.load(.seq_cst)) {
            try ws.writeMessage("{\"op\":11}", .text);
            return;
        }
        const message = ws.readSmallMessage() catch |err| {
            if (mock.stop.load(.seq_cst) or mock.drop_ws.load(.seq_cst) or connectionEnded(err)) return;
            return err;
        };
        if (mock.wake_requested.load(.seq_cst)) {
            try ws.writeMessage("{\"op\":11}", .text);
            return;
        }
        if (message.opcode != .text) continue;
        try handleGatewayPayload(mock, ws, message.data);
    }
}

fn handleGatewayPayload(mock: *Mock, ws: *std.http.Server.WebSocket, payload: []const u8) !void {
    const Envelope = struct {
        op: i64 = -1,
        d: ?std.json.Value = null,
    };
    var parsed = try std.json.parseFromSlice(Envelope, mock.allocator, payload, .{
        .ignore_unknown_fields = true,
    });
    defer parsed.deinit();

    switch (parsed.value.op) {
        1 => {
            _ = mock.heartbeat_acks.fetchAdd(1, .seq_cst);
            try ws.writeMessage("{\"op\":11}", .text);
        },
        2 => {
            mock.identified.store(true, .seq_cst);
            const ready = try std.fmt.allocPrint(mock.allocator,
                \\{{"op":0,"s":{d},"t":"READY","d":{{"version":1,"session_id":"{s}","user":{{"id":"bot","username":"e2e"}},"shard":[0,1]}}}}
            , .{ mock.nextSeq(), mock.session_id });
            defer mock.allocator.free(ready);
            try ws.writeMessage(ready, .text);
        },
        6 => {
            mock.resumed.store(true, .seq_cst);
            mock.identified.store(true, .seq_cst);
            if (parsed.value.d) |data| {
                if (data == .object) {
                    if (data.object.get("seq")) |seq_val| {
                        if (seq_val == .integer) mock.resume_seq.store(seq_val.integer, .seq_cst);
                    }
                    if (data.object.get("session_id")) |sid| {
                        if (sid == .string and std.mem.eql(u8, sid.string, mock.session_id)) {
                            mock.resume_session_ok.store(true, .seq_cst);
                        }
                    }
                }
            }
            try ws.writeMessage("{\"op\":0,\"t\":\"RESUMED\",\"d\":{}}", .text);
        },
        else => {},
    }
}

test "qq mock stays on loopback" {
    const io = std.testing.io;
    var mock = try Mock.start(std.testing.allocator, io);
    defer mock.deinit();
    const url = try mock.gatewayWsUrl(std.testing.allocator);
    defer std.testing.allocator.free(url);
    try std.testing.expect(net.isLoopbackUrl(url));
}
