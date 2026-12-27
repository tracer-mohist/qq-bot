//! QQ Bot REST helpers for C2C, group, and streaming C2C messages.

const std = @import("std");
const token = @import("token.zig");

pub const default_api_base = token.default_api_base;
pub const max_suggest_prompts = 3;
pub const max_suggest_prompt_chars = 20;

const log = std.log.scoped(.qq_api_rest);

pub const Markdown = struct {
    content: []const u8,
    force_verify_image_resource: ?bool = null,
};

pub const Media = struct {
    file_info: []const u8,
};

pub const MessageReference = struct {
    message_id: []const u8,
};

pub const SuggestPrompt = struct {
    text: []const u8,
};

pub const Keyboard = struct {
    id: ?[]const u8 = null,
};

pub const OutgoingMessage = struct {
    msg_type: i32 = 0,
    content: ?[]const u8 = null,
    markdown: ?Markdown = null,
    keyboard: ?Keyboard = null,
    msg_id: ?[]const u8 = null,
    event_id: ?[]const u8 = null,
    msg_seq: ?i32 = null,
    media: ?Media = null,
    message_reference: ?MessageReference = null,
    is_wakeup: ?bool = null,
    suggest_prompt: ?[]const SuggestPrompt = null,
};

pub const StreamChunk = struct {
    input_mode: ?[]const u8 = null,
    input_state: ?i32 = null,
    index: ?i32 = null,
    content_type: ?[]const u8 = null,
    content_raw: ?[]const u8 = null,
    event_id: ?[]const u8 = null,
    msg_id: ?[]const u8 = null,
    stream_msg_id: ?[]const u8 = null,
    msg_seq: ?i32 = null,
    is_wakeup: ?bool = null,
    suggest_prompt: ?[]const SuggestPrompt = null,
};

pub const ExtInfo = struct {
    ref_idx: ?[]const u8 = null,
};

pub const SendResult = struct {
    id: []const u8,
    timestamp: ?[]const u8 = null,
    ext_info: ?ExtInfo = null,
    remain_msg_len: ?i64 = null,
};

pub const ApiError = struct {
    http_status: u16,
    err_code: ?i64 = null,
    trace_id: ?[]u8 = null,
    allocator: ?std.mem.Allocator = null,

    pub fn deinit(self: *ApiError) void {
        if (self.trace_id) |trace| {
            if (self.allocator) |allocator| allocator.free(trace);
        }
        self.* = undefined;
    }
};

pub const ParsedResult = struct {
    arena: *std.heap.ArenaAllocator,
    result: SendResult,

    pub fn deinit(self: *ParsedResult) void {
        const allocator = self.arena.child_allocator;
        self.arena.deinit();
        allocator.destroy(self.arena);
        self.* = undefined;
    }
};

/// REST send outcome. `.rejected` keeps HTTP status and `err_code` for the caller.
pub const SendOutcome = union(enum) {
    sent: ParsedResult,
    rejected: ApiError,

    pub fn deinit(self: *SendOutcome) void {
        switch (self.*) {
            .sent => self.sent.deinit(),
            .rejected => self.rejected.deinit(),
        }
        self.* = undefined;
    }
};

pub const Error = error{
    InvalidOpenId,
    InvalidSuggestPrompt,
    InvalidReplyKey,
    RequestFailed,
    ApiRejected,
    InvalidResponse,
};

/// Incrementing `msg_seq` values for replies that share a `msg_id`.
/// QQ deduplicates on the pair `(msg_id, msg_seq)`.
pub const ReplySeq = struct {
    next_seq: i32 = 1,

    pub fn next(self: *ReplySeq) i32 {
        const seq = self.next_seq;
        self.next_seq += 1;
        if (self.next_seq < 1) self.next_seq = 1;
        return seq;
    }
};

pub const Client = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    http: *std.http.Client,
    tokens: *token.Manager,
    api_base: []const u8 = default_api_base,
    max_attempts: u8 = 3,

    pub fn sendC2c(self: *Client, user_openid: []const u8, message: OutgoingMessage) !SendOutcome {
        try validateOpenId(user_openid);
        try validateSuggest(message.suggest_prompt);
        try validateReplyKeys(message.msg_id, message.event_id);
        const path = try joinPath(self.allocator, "/v2/users/", user_openid, "/messages");
        defer self.allocator.free(path);
        return self.postJson(path, message);
    }

    pub fn sendGroup(self: *Client, group_openid: []const u8, message: OutgoingMessage) !SendOutcome {
        try validateOpenId(group_openid);
        try validateSuggest(message.suggest_prompt);
        try validateReplyKeys(message.msg_id, message.event_id);
        const path = try joinPath(self.allocator, "/v2/groups/", group_openid, "/messages");
        defer self.allocator.free(path);
        return self.postJson(path, message);
    }

    pub fn replyC2c(self: *Client, user_openid: []const u8, msg_id: []const u8, content: []const u8, msg_seq: i32) !SendOutcome {
        return self.sendC2c(user_openid, .{
            .msg_type = 0,
            .content = content,
            .msg_id = msg_id,
            .msg_seq = msg_seq,
        });
    }

    pub fn replyGroup(self: *Client, group_openid: []const u8, msg_id: []const u8, content: []const u8, msg_seq: i32) !SendOutcome {
        return self.sendGroup(group_openid, .{
            .msg_type = 0,
            .content = content,
            .msg_id = msg_id,
            .msg_seq = msg_seq,
        });
    }

    pub fn sendC2cStream(self: *Client, user_openid: []const u8, chunk: StreamChunk) !SendOutcome {
        try validateOpenId(user_openid);
        try validateSuggest(chunk.suggest_prompt);
        try validateReplyKeys(chunk.msg_id, chunk.event_id);
        const path = try joinPath(self.allocator, "/v2/users/", user_openid, "/stream_messages");
        defer self.allocator.free(path);
        return self.postJson(path, chunk);
    }

    fn postJson(self: *Client, path: []const u8, payload: anytype) !SendOutcome {
        var body_writer: std.Io.Writer.Allocating = .init(self.allocator);
        defer body_writer.deinit();
        try std.json.Stringify.value(payload, .{ .emit_null_optional_fields = false }, &body_writer.writer);

        var attempt: u8 = 0;
        var refreshed = false;
        while (attempt < self.max_attempts) : (attempt += 1) {
            const access = try self.tokens.get();
            var auth_buf: [512]u8 = undefined;
            const authorization = try std.fmt.bufPrint(&auth_buf, "QQBot {s}", .{access});

            var url_writer: std.Io.Writer.Allocating = .init(self.allocator);
            defer url_writer.deinit();
            try url_writer.writer.print("{s}{s}", .{ self.api_base, path });

            var response_writer: std.Io.Writer.Allocating = .init(self.allocator);
            defer response_writer.deinit();

            const fetch_result = self.http.fetch(.{
                .location = .{ .url = url_writer.written() },
                .method = .POST,
                .payload = body_writer.written(),
                .response_writer = &response_writer.writer,
                .headers = .{
                    .content_type = .{ .override = "application/json; charset=utf-8" },
                    .authorization = .{ .override = authorization },
                    .user_agent = .{ .override = "qq-api/0.1.0" },
                },
            }) catch |err| {
                log.warn("REST request failed: {s}", .{@errorName(err)});
                if (attempt + 1 == self.max_attempts) return error.RequestFailed;
                try backoff(self.io, attempt);
                continue;
            };

            const status: u16 = @backingInt(fetch_result.status);
            var parsed_err = parseApiError(self.allocator, status, response_writer.written());
            defer if (parsed_err) |*api_err| api_err.deinit();
            if (parsed_err) |api_err| {
                log.warn("REST rejected status={d} err_code={?d}", .{ api_err.http_status, api_err.err_code });
                if (!refreshed and api_err.err_code == 40011027) {
                    _ = try self.tokens.forceRefresh();
                    refreshed = true;
                    continue;
                }
                if (isRetryable(api_err) and attempt + 1 < self.max_attempts) {
                    try backoff(self.io, attempt);
                    continue;
                }
                const rejected = api_err;
                parsed_err = null;
                return .{ .rejected = rejected };
            }

            return .{ .sent = try parseSendResult(self.allocator, response_writer.written()) };
        }
        return error.RequestFailed;
    }
};

pub fn encodeJson(allocator: std.mem.Allocator, value: anytype) ![]u8 {
    var writer: std.Io.Writer.Allocating = .init(allocator);
    errdefer writer.deinit();
    try std.json.Stringify.value(value, .{ .emit_null_optional_fields = false }, &writer.writer);
    return writer.toOwnedSlice();
}

pub fn parseSendResult(allocator: std.mem.Allocator, body: []const u8) !ParsedResult {
    const arena = try allocator.create(std.heap.ArenaAllocator);
    errdefer allocator.destroy(arena);
    arena.* = std.heap.ArenaAllocator.init(allocator);
    errdefer arena.deinit();
    const result = try std.json.parseFromSliceLeaky(SendResult, arena.allocator(), body, .{
        .ignore_unknown_fields = true,
        .allocate = .alloc_always,
    });
    if (result.id.len == 0) return error.InvalidResponse;
    return .{ .arena = arena, .result = result };
}

pub fn parseApiError(allocator: std.mem.Allocator, status: u16, body: []const u8) ?ApiError {
    var parsed = std.json.parseFromSlice(std.json.Value, allocator, body, .{}) catch {
        if (status < 200 or status >= 300) return .{ .http_status = status };
        return null;
    };
    defer parsed.deinit();
    if (parsed.value != .object) {
        if (status < 200 or status >= 300) return .{ .http_status = status };
        return null;
    }
    const obj = parsed.value.object;
    const err_code = if (obj.get("err_code")) |v| jsonInt(v) else if (obj.get("code")) |v| jsonInt(v) else null;
    const trace_id = dupeTraceId(allocator, obj.get("trace_id"));
    if (err_code) |code| {
        if (code != 0) {
            return .{
                .http_status = status,
                .err_code = code,
                .trace_id = trace_id,
                .allocator = if (trace_id != null) allocator else null,
            };
        }
    }
    if (status < 200 or status >= 300) {
        return .{
            .http_status = status,
            .err_code = err_code,
            .trace_id = trace_id,
            .allocator = if (trace_id != null) allocator else null,
        };
    }
    if (trace_id) |trace| allocator.free(trace);
    return null;
}

fn dupeTraceId(allocator: std.mem.Allocator, value: ?std.json.Value) ?[]u8 {
    const item = value orelse return null;
    if (item != .string or item.string.len == 0) return null;
    return allocator.dupe(u8, item.string) catch null;
}

pub fn isRetryable(err: ApiError) bool {
    if (err.err_code) |code| {
        if (code == 40011027) return true;
        if (code >= 50000000 and code <= 59999999) return true;
        if (code == 50001 or code == 50002) return true;
    }
    return err.http_status == 429 or err.http_status >= 500;
}

fn backoff(io: std.Io, attempt: u8) !void {
    var jitter: [1]u8 = undefined;
    io.random(&jitter);
    const base_ms: i64 = @as(i64, 200) << @intCast(attempt);
    const extra_ms: i64 = jitter[0] % 100;
    try io.sleep(.fromMilliseconds(base_ms + extra_ms), .awake);
}

fn validateReplyKeys(msg_id: ?[]const u8, event_id: ?[]const u8) Error!void {
    if (msg_id != null and event_id != null) return error.InvalidReplyKey;
}

fn validateOpenId(openid: []const u8) Error!void {
    if (openid.len == 0) return error.InvalidOpenId;
    for (openid) |c| {
        if (c == '/' or c == '?' or c == '#' or c <= 0x20) return error.InvalidOpenId;
    }
}

fn validateSuggest(prompts: ?[]const SuggestPrompt) Error!void {
    const list = prompts orelse return;
    if (list.len == 0 or list.len > max_suggest_prompts) return error.InvalidSuggestPrompt;
    for (list) |prompt| {
        if (prompt.text.len == 0) return error.InvalidSuggestPrompt;
        const chars = std.unicode.utf8CountCodepoints(prompt.text) catch return error.InvalidSuggestPrompt;
        if (chars > max_suggest_prompt_chars) return error.InvalidSuggestPrompt;
    }
}

fn joinPath(allocator: std.mem.Allocator, prefix: []const u8, openid: []const u8, suffix: []const u8) ![]u8 {
    var writer: std.Io.Writer.Allocating = .init(allocator);
    errdefer writer.deinit();
    try writer.writer.writeAll(prefix);
    try percentEncodeSegment(&writer.writer, openid);
    try writer.writer.writeAll(suffix);
    return writer.toOwnedSlice();
}

fn percentEncodeSegment(writer: *std.Io.Writer, raw: []const u8) !void {
    for (raw) |c| {
        const unreserved = switch (c) {
            'A'...'Z', 'a'...'z', '0'...'9', '-', '.', '_', '~' => true,
            else => false,
        };
        if (unreserved) {
            try writer.writeByte(c);
        } else {
            try writer.print("%{X:0>2}", .{c});
        }
    }
}

fn jsonInt(value: std.json.Value) ?i64 {
    return switch (value) {
        .integer => |n| n,
        .string, .number_string => |s| std.fmt.parseInt(i64, s, 10) catch null,
        else => null,
    };
}

test "encode text C2C body omits nulls" {
    const json = try encodeJson(std.testing.allocator, OutgoingMessage{
        .msg_type = 0,
        .content = "hello",
        .msg_id = "ROBOT1.0_x",
        .msg_seq = 1,
    });
    defer std.testing.allocator.free(json);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"content\":\"hello\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "markdown") == null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"msg_seq\":1") != null);
}

test "encode quote reply includes message_reference" {
    const json = try encodeJson(std.testing.allocator, OutgoingMessage{
        .msg_type = 0,
        .content = "quoted-reply",
        .msg_id = "ROBOT1.0_x",
        .msg_seq = 2,
        .message_reference = .{ .message_id = "REFIDX_1==" },
    });
    defer std.testing.allocator.free(json);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"message_id\":\"REFIDX_1==\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"msg_seq\":2") != null);
}

test "reply seq increments for dedup" {
    var seq: ReplySeq = .{};
    try std.testing.expectEqual(@as(i32, 1), seq.next());
    try std.testing.expectEqual(@as(i32, 2), seq.next());
    try std.testing.expectEqual(@as(i32, 3), seq.next());
}

test "encode stream chunk" {
    const json = try encodeJson(std.testing.allocator, StreamChunk{
        .input_mode = "replace",
        .input_state = 1,
        .index = 0,
        .content_type = "markdown",
        .content_raw = "partial",
        .msg_id = "ROBOT1.0_x",
        .msg_seq = 1,
    });
    defer std.testing.allocator.free(json);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"input_mode\":\"replace\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "stream_msg_id") == null);
}

test "parse send result and api error" {
    var parsed = try parseSendResult(std.testing.allocator,
        \\{"id":"ROBOT1.0_ok","timestamp":"2026-07-21T10:30:00+08:00","ext_info":{"ref_idx":"REF"}}
    );
    defer parsed.deinit();
    try std.testing.expectEqualStrings("ROBOT1.0_ok", parsed.result.id);
    try std.testing.expectEqualStrings("REF", parsed.result.ext_info.?.ref_idx.?);

    var err = parseApiError(std.testing.allocator, 200,
        \\{"err_code":40034005,"message":"expired","trace_id":"abc"}
    ).?;
    defer err.deinit();
    try std.testing.expectEqual(@as(?i64, 40034005), err.err_code);
    try std.testing.expectEqualStrings("abc", err.trace_id.?);
    try std.testing.expect(!isRetryable(err));
    try std.testing.expect(isRetryable(.{ .http_status = 200, .err_code = 40011027 }));
    try std.testing.expect(isRetryable(.{ .http_status = 500, .err_code = 50011003 }));
}

test "reject invalid openid and suggest_prompt" {
    try std.testing.expectError(error.InvalidOpenId, validateOpenId(""));
    try std.testing.expectError(error.InvalidOpenId, validateOpenId("a/b"));
    try std.testing.expectError(error.InvalidReplyKey, validateReplyKeys("m", "e"));
    try std.testing.expectError(error.InvalidSuggestPrompt, validateSuggest(&.{.{ .text = "" }}));
    const too_many = [_]SuggestPrompt{ .{ .text = "a" }, .{ .text = "b" }, .{ .text = "c" }, .{ .text = "d" } };
    try std.testing.expectError(error.InvalidSuggestPrompt, validateSuggest(&too_many));
}

const MockState = struct {
    io: std.Io,
    server: std.Io.net.Server,
    token_hits: std.atomic.Value(u32) = .init(0),
    send_hits: std.atomic.Value(u32) = .init(0),
    last_path: [256]u8 = undefined,
    last_path_len: usize = 0,
    last_auth: [256]u8 = undefined,
    last_auth_len: usize = 0,
    last_body: [1024]u8 = undefined,
    last_body_len: usize = 0,
    fail_token_once: bool = false,
    expire_token_once: bool = false,
    reject_status: std.http.Status = .ok,
    reject_body: ?[]const u8 = null,
    stop: std.atomic.Value(bool) = .init(false),
};

fn mockServe(state: *MockState) void {
    while (!state.stop.load(.acquire)) {
        const stream = state.server.accept(state.io) catch return;
        defer stream.close(state.io);
        handleMock(state, stream) catch {};
    }
}

fn handleMock(state: *MockState, stream: std.Io.net.Stream) !void {
    var recv_buf: [4096]u8 = undefined;
    var send_buf: [4096]u8 = undefined;
    var reader = stream.reader(state.io, &recv_buf);
    var writer = stream.writer(state.io, &send_buf);
    var server = std.http.Server.init(&reader.interface, &writer.interface);

    while (true) {
        var request = server.receiveHead() catch return;

        var auth_it = request.iterateHeaders();
        while (auth_it.next()) |header| {
            if (std.ascii.eqlIgnoreCase(header.name, "authorization")) {
                const n = @min(header.value.len, state.last_auth.len);
                @memcpy(state.last_auth[0..n], header.value[0..n]);
                state.last_auth_len = n;
            }
        }

        const target = request.head.target;
        const path_len = @min(target.len, state.last_path.len);
        @memcpy(state.last_path[0..path_len], target[0..path_len]);
        state.last_path_len = path_len;

        var body_buf: [1024]u8 = undefined;
        const body_reader = try request.readerExpectContinue(&body_buf);
        state.last_body_len = 0;
        while (state.last_body_len < state.last_body.len) {
            const n = body_reader.readSliceShort(state.last_body[state.last_body_len..]) catch break;
            if (n == 0) break;
            state.last_body_len += n;
        }

        const keep_alive = request.head.keep_alive;
        if (std.mem.eql(u8, target, "/app/getAppAccessToken")) {
            const hits = state.token_hits.fetchAdd(1, .acq_rel);
            if (state.fail_token_once and hits == 0) {
                try request.respond("{\"code\":100016,\"message\":\"invalid\"}", .{
                    .keep_alive = keep_alive,
                    .extra_headers = &.{.{ .name = "content-type", .value = "application/json" }},
                });
            } else {
                try request.respond("{\"access_token\":\"tok_live\",\"expires_in\":\"7200\"}", .{
                    .keep_alive = keep_alive,
                    .extra_headers = &.{.{ .name = "content-type", .value = "application/json" }},
                });
            }
        } else {
            const hits = state.send_hits.fetchAdd(1, .acq_rel);
            if (state.expire_token_once and hits == 0) {
                try request.respond("{\"err_code\":40011027,\"message\":\"expired\"}", .{
                    .keep_alive = keep_alive,
                    .extra_headers = &.{.{ .name = "content-type", .value = "application/json" }},
                });
            } else if (state.reject_body) |body| {
                try request.respond(body, .{
                    .status = state.reject_status,
                    .keep_alive = keep_alive,
                    .extra_headers = &.{.{ .name = "content-type", .value = "application/json" }},
                });
            } else {
                try request.respond("{\"id\":\"msg_1\",\"timestamp\":\"2026-07-21T10:30:00+08:00\"}", .{
                    .keep_alive = keep_alive,
                    .extra_headers = &.{.{ .name = "content-type", .value = "application/json" }},
                });
            }
        }
        if (!keep_alive) return;
    }
}

fn startMock(state: *MockState) !u16 {
    const addr = try std.Io.net.IpAddress.parseIp4("127.0.0.1", 0);
    state.server = try addr.listen(state.io, .{ .reuse_address = true });
    return state.server.socket.address.getPort();
}

test "token fetch and C2C send against local mock" {
    const io = std.testing.io;
    var state: MockState = .{
        .io = io,
        .server = undefined,
    };
    const port = try startMock(&state);
    defer state.server.deinit(io);
    const thread = try std.Thread.spawn(.{}, mockServe, .{&state});
    defer {
        state.stop.store(true, .release);
        // Unblock accept by connecting once.
        if (std.Io.net.IpAddress.parseIp4("127.0.0.1", port)) |addr| {
            if (addr.connect(io, .{ .mode = .stream })) |stream| stream.close(io) else |_| {}
        } else |_| {}
        thread.join();
    }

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

    var client: Client = .{
        .allocator = std.testing.allocator,
        .io = io,
        .http = &http,
        .tokens = &tokens,
        .api_base = api_base,
        .max_attempts = 2,
    };

    var sent = try expectSent(try client.sendC2c("USEROPENID", .{
        .content = "hello",
        .msg_id = "ROBOT1.0_x",
        .msg_seq = 1,
    }));
    defer sent.deinit();
    try std.testing.expectEqualStrings("msg_1", sent.result.id);
    try std.testing.expectEqualStrings("/v2/users/USEROPENID/messages", state.last_path[0..state.last_path_len]);
    try std.testing.expectEqualStrings("QQBot tok_live", state.last_auth[0..state.last_auth_len]);
    try std.testing.expect(std.mem.indexOf(u8, state.last_body[0..state.last_body_len], "\"content\":\"hello\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, state.last_body[0..state.last_body_len], "tok_live") == null);
    try std.testing.expect(std.mem.indexOf(u8, state.last_auth[0..state.last_auth_len], "tok_live") != null);
    const redacted_auth = try token.redact(std.testing.allocator, state.last_auth[0..state.last_auth_len], &.{"tok_live"});
    defer std.testing.allocator.free(redacted_auth);
    try std.testing.expect(std.mem.indexOf(u8, redacted_auth, "tok_live") == null);
    try std.testing.expect(std.mem.indexOf(u8, redacted_auth, token.redacted_label) != null);
}

test "group send and stream send paths" {
    const io = std.testing.io;
    var state: MockState = .{ .io = io, .server = undefined };
    const port = try startMock(&state);
    defer state.server.deinit(io);
    const thread = try std.Thread.spawn(.{}, mockServe, .{&state});
    defer {
        state.stop.store(true, .release);
        if (std.Io.net.IpAddress.parseIp4("127.0.0.1", port)) |addr| {
            if (addr.connect(io, .{ .mode = .stream })) |stream| stream.close(io) else |_| {}
        } else |_| {}
        thread.join();
    }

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
    var client: Client = .{
        .allocator = std.testing.allocator,
        .io = io,
        .http = &http,
        .tokens = &tokens,
        .api_base = api_base,
    };

    var group = try expectSent(try client.sendGroup("GROUPOPENID", .{ .content = "hi", .msg_id = "m", .msg_seq = 1 }));
    defer group.deinit();
    try std.testing.expectEqualStrings("/v2/groups/GROUPOPENID/messages", state.last_path[0..state.last_path_len]);

    var stream = try expectSent(try client.sendC2cStream("USEROPENID", .{
        .input_mode = "append",
        .input_state = 1,
        .index = 0,
        .content_type = "text",
        .content_raw = "part",
        .msg_id = "m",
        .msg_seq = 1,
    }));
    defer stream.deinit();
    try std.testing.expectEqualStrings("/v2/users/USEROPENID/stream_messages", state.last_path[0..state.last_path_len]);
}

test "refresh token after 40011027" {
    const io = std.testing.io;
    var state: MockState = .{ .io = io, .server = undefined, .expire_token_once = true };
    const port = try startMock(&state);
    defer state.server.deinit(io);
    const thread = try std.Thread.spawn(.{}, mockServe, .{&state});
    defer {
        state.stop.store(true, .release);
        if (std.Io.net.IpAddress.parseIp4("127.0.0.1", port)) |addr| {
            if (addr.connect(io, .{ .mode = .stream })) |stream| stream.close(io) else |_| {}
        } else |_| {}
        thread.join();
    }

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
    var client: Client = .{
        .allocator = std.testing.allocator,
        .io = io,
        .http = &http,
        .tokens = &tokens,
        .api_base = api_base,
        .max_attempts = 3,
    };

    var sent = try expectSent(try client.sendC2c("USEROPENID", .{ .content = "hello", .msg_id = "m", .msg_seq = 1 }));
    defer sent.deinit();
    try std.testing.expectEqual(@as(u32, 2), state.token_hits.load(.acquire));
    try std.testing.expectEqual(@as(u32, 2), state.send_hits.load(.acquire));
}

test "token endpoint business error" {
    const io = std.testing.io;
    var state: MockState = .{ .io = io, .server = undefined, .fail_token_once = true };
    const port = try startMock(&state);
    defer state.server.deinit(io);
    const thread = try std.Thread.spawn(.{}, mockServe, .{&state});
    defer {
        state.stop.store(true, .release);
        if (std.Io.net.IpAddress.parseIp4("127.0.0.1", port)) |addr| {
            if (addr.connect(io, .{ .mode = .stream })) |stream| stream.close(io) else |_| {}
        } else |_| {}
        thread.join();
    }

    var http: std.http.Client = .{ .allocator = std.testing.allocator, .io = io };
    defer http.deinit();
    var base_buf: [64]u8 = undefined;
    const api_base = try std.fmt.bufPrint(&base_buf, "http://127.0.0.1:{d}", .{port});
    try std.testing.expectError(error.TokenRejected, token.fetch(std.testing.allocator, &http, api_base, .{
        .app_id = "app",
        .client_secret = "bad",
    }));
}

fn stopMock(state: *MockState, port: u16, thread: std.Thread) void {
    state.stop.store(true, .release);
    if (std.Io.net.IpAddress.parseIp4("127.0.0.1", port)) |addr| {
        if (addr.connect(state.io, .{ .mode = .stream })) |stream| stream.close(state.io) else |_| {}
    } else |_| {}
    thread.join();
}

fn expectSent(outcome: SendOutcome) !ParsedResult {
    switch (outcome) {
        .sent => |parsed| return parsed,
        .rejected => |api_err| {
            var rejected = api_err;
            rejected.deinit();
            return error.TestUnexpectedResult;
        },
    }
}

fn expectRejected(outcome: SendOutcome, http_status: u16, err_code: ?i64) !ApiError {
    switch (outcome) {
        .rejected => |api_err| {
            errdefer {
                var rejected = api_err;
                rejected.deinit();
            }
            try std.testing.expectEqual(http_status, api_err.http_status);
            try std.testing.expectEqual(err_code, api_err.err_code);
            return api_err;
        },
        .sent => |parsed| {
            var sent = parsed;
            sent.deinit();
            return error.TestUnexpectedResult;
        },
    }
}

test "C2C reply path sends msg_id and msg_seq" {
    const io = std.testing.io;
    var state: MockState = .{ .io = io, .server = undefined };
    const port = try startMock(&state);
    defer state.server.deinit(io);
    const thread = try std.Thread.spawn(.{}, mockServe, .{&state});
    defer stopMock(&state, port, thread);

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
    var client: Client = .{
        .allocator = std.testing.allocator,
        .io = io,
        .http = &http,
        .tokens = &tokens,
        .api_base = api_base,
    };

    var seq: ReplySeq = .{};
    var first = try expectSent(try client.replyC2c("USEROPENID", "ROBOT1.0_c2c", "pong", seq.next()));
    defer first.deinit();
    try std.testing.expectEqualStrings("/v2/users/USEROPENID/messages", state.last_path[0..state.last_path_len]);
    try std.testing.expect(std.mem.indexOf(u8, state.last_body[0..state.last_body_len], "\"msg_id\":\"ROBOT1.0_c2c\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, state.last_body[0..state.last_body_len], "\"msg_seq\":1") != null);
    try std.testing.expect(std.mem.indexOf(u8, state.last_body[0..state.last_body_len], "\"content\":\"pong\"") != null);

    var second = try expectSent(try client.replyC2c("USEROPENID", "ROBOT1.0_c2c", "pong-2", seq.next()));
    defer second.deinit();
    try std.testing.expect(std.mem.indexOf(u8, state.last_body[0..state.last_body_len], "\"msg_seq\":2") != null);
}

test "group reply path sends msg_id and msg_seq" {
    const io = std.testing.io;
    var state: MockState = .{ .io = io, .server = undefined };
    const port = try startMock(&state);
    defer state.server.deinit(io);
    const thread = try std.Thread.spawn(.{}, mockServe, .{&state});
    defer stopMock(&state, port, thread);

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
    var client: Client = .{
        .allocator = std.testing.allocator,
        .io = io,
        .http = &http,
        .tokens = &tokens,
        .api_base = api_base,
    };

    var replied = try expectSent(try client.replyGroup("GROUPOPENID", "ROBOT1.0_grp", "ack", 1));
    defer replied.deinit();
    try std.testing.expectEqualStrings("/v2/groups/GROUPOPENID/messages", state.last_path[0..state.last_path_len]);
    try std.testing.expect(std.mem.indexOf(u8, state.last_body[0..state.last_body_len], "\"msg_id\":\"ROBOT1.0_grp\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, state.last_body[0..state.last_body_len], "\"msg_seq\":1") != null);
    try std.testing.expect(std.mem.indexOf(u8, state.last_body[0..state.last_body_len], "\"content\":\"ack\"") != null);
}

test "quoted C2C reply sends message_reference" {
    const io = std.testing.io;
    var state: MockState = .{ .io = io, .server = undefined };
    const port = try startMock(&state);
    defer state.server.deinit(io);
    const thread = try std.Thread.spawn(.{}, mockServe, .{&state});
    defer stopMock(&state, port, thread);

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
    var client: Client = .{
        .allocator = std.testing.allocator,
        .io = io,
        .http = &http,
        .tokens = &tokens,
        .api_base = api_base,
    };

    var sent = try expectSent(try client.sendC2c("USEROPENID", .{
        .content = "quoted-reply",
        .msg_id = "ROBOT1.0_c2c",
        .msg_seq = 1,
        .message_reference = .{ .message_id = "REFIDX_1==" },
    }));
    defer sent.deinit();
    try std.testing.expectEqualStrings("/v2/users/USEROPENID/messages", state.last_path[0..state.last_path_len]);
    try std.testing.expect(std.mem.indexOf(u8, state.last_body[0..state.last_body_len], "\"message_id\":\"REFIDX_1==\"") != null);
}

test "reply helpers reject empty openid" {
    var http: std.http.Client = .{ .allocator = std.testing.allocator, .io = std.testing.io };
    defer http.deinit();
    var tokens: token.Manager = .{
        .allocator = std.testing.allocator,
        .io = std.testing.io,
        .http = &http,
        .api_base = "http://127.0.0.1:1",
        .credentials = .{ .app_id = "app", .client_secret = "secretsecretsecretsecretsecr" },
    };
    defer tokens.deinit();
    var client: Client = .{
        .allocator = std.testing.allocator,
        .io = std.testing.io,
        .http = &http,
        .tokens = &tokens,
        .api_base = "http://127.0.0.1:1",
    };
    try std.testing.expectError(error.InvalidOpenId, client.replyC2c("", "m", "hi", 1));
    try std.testing.expectError(error.InvalidOpenId, client.replyGroup("a/b", "m", "hi", 1));
}

test "rejected send exposes http status and err_code" {
    const io = std.testing.io;
    var state: MockState = .{
        .io = io,
        .server = undefined,
        .reject_status = .ok,
        .reject_body = "{\"err_code\":40054005,\"message\":\"duplicate\",\"trace_id\":\"rej-1\"}",
    };
    const port = try startMock(&state);
    defer state.server.deinit(io);
    const thread = try std.Thread.spawn(.{}, mockServe, .{&state});
    defer stopMock(&state, port, thread);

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
    var client: Client = .{
        .allocator = std.testing.allocator,
        .io = io,
        .http = &http,
        .tokens = &tokens,
        .api_base = api_base,
        .max_attempts = 1,
    };

    var c2c = try expectRejected(try client.sendC2c("USEROPENID", .{
        .content = "hello",
        .msg_id = "ROBOT1.0_x",
        .msg_seq = 1,
    }), 200, 40054005);
    defer c2c.deinit();
    try std.testing.expectEqualStrings("rej-1", c2c.trace_id.?);

    var reply_c2c = try expectRejected(try client.replyC2c("USEROPENID", "ROBOT1.0_x", "pong", 1), 200, 40054005);
    defer reply_c2c.deinit();

    var group = try expectRejected(try client.sendGroup("GROUPOPENID", .{
        .content = "hi",
        .msg_id = "m",
        .msg_seq = 1,
    }), 200, 40054005);
    defer group.deinit();

    var reply_group = try expectRejected(try client.replyGroup("GROUPOPENID", "ROBOT1.0_grp", "ack", 1), 200, 40054005);
    defer reply_group.deinit();

    var stream = try expectRejected(try client.sendC2cStream("USEROPENID", .{
        .input_mode = "append",
        .input_state = 1,
        .index = 0,
        .content_type = "text",
        .content_raw = "part",
        .msg_id = "m",
        .msg_seq = 1,
    }), 200, 40054005);
    defer stream.deinit();

    state.reject_status = .too_many_requests;
    state.reject_body = "{\"err_code\":40011003,\"message\":\"too fast\"}";
    var limited = try expectRejected(try client.sendC2c("USEROPENID", .{
        .content = "hello",
        .msg_id = "ROBOT1.0_x",
        .msg_seq = 1,
    }), 429, 40011003);
    defer limited.deinit();
}
