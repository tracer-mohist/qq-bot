//! DeepSeek Chat Completions client.
//!
//! The API key is read only from `DEEPSEEK_API_KEY`. The key is never written
//! to logs, error names, or returned diagnostics.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const sse = @import("sse.zig");
const timeout_mod = @import("timeout.zig");
const types = @import("types.zig");
const fixtures = @import("fixtures.zig");

pub const Timeouts = timeout_mod.Timeouts;

pub const Options = struct {
    base_url: []const u8 = types.default_base_url,
    timeouts: Timeouts = .{},
    max_retries: u8 = 2,
    retry_backoff: Io.Duration = timeout_mod.ClockNs.durationMs(200),
    max_retry_backoff: Io.Duration = timeout_mod.ClockNs.durationSeconds(8),
    max_response_bytes: usize = 8 * 1024 * 1024,
    user_agent: []const u8 = "qq-bot-deepseek/0.1",
};

pub const InitError = error{
    MissingApiKey,
    EmptyApiKey,
} || Allocator.Error || std.process.Environ.GetAllocError;

pub const Error = error{
    Timeout,
    RateLimited,
    ServerError,
    Unauthorized,
    InsufficientBalance,
    InvalidRequest,
    HttpError,
    InvalidResponse,
    StreamTruncated,
    ResponseTooLarge,
    EventTooLarge,
} || Allocator.Error || Io.Cancelable || std.http.Client.RequestError || std.http.Client.Request.ReceiveHeadError || Io.Reader.Error || Io.Writer.Error || std.json.ParseError(std.json.Scanner) || std.Uri.ParseError;

pub const Failure = struct {
    status: u16 = 0,
    kind: ?types.FailureKind = null,
    retry_after_seconds: ?u64 = null,
    message: []const u8 = "",
};

pub const OwnedCompletion = struct {
    parsed: std.json.Parsed(types.ChatCompletion),

    pub fn deinit(self: *OwnedCompletion) void {
        self.parsed.deinit();
        self.* = undefined;
    }

    pub fn value(self: *const OwnedCompletion) types.ChatCompletion {
        return self.parsed.value;
    }
};

const Impl = struct {
    allocator: Allocator,
    inner_io: Io,
    timeout_io: timeout_mod.TimeoutIo,
    http: std.http.Client,
    api_key: []u8,
    authorization: []u8,
    base_url: []u8,
    options: Options,
    last_failure: Failure = .{},
    last_failure_message: std.ArrayList(u8) = .empty,

    fn init(
        allocator: Allocator,
        io: Io,
        environ: std.process.Environ,
        options: Options,
    ) InitError!Impl {
        const api_key = try loadApiKey(allocator, environ);
        errdefer freeSecret(allocator, api_key);

        const authorization = try std.fmt.allocPrint(allocator, "Bearer {s}", .{api_key});
        errdefer freeSecret(allocator, authorization);

        const base_url = try allocator.dupe(u8, trimTrailingSlash(options.base_url));
        errdefer allocator.free(base_url);

        var client: Impl = .{
            .allocator = allocator,
            .inner_io = io,
            .timeout_io = timeout_mod.TimeoutIo.init(io),
            .http = undefined,
            .api_key = api_key,
            .authorization = authorization,
            .base_url = base_url,
            .options = options,
        };
        client.http = .{
            .allocator = allocator,
            .io = io,
        };
        return client;
    }

    fn syncIo(self: *Impl) void {
        self.http.io = self.timeout_io.io();
    }

    fn deinit(self: *Impl) void {
        self.syncIo();
        self.http.deinit();
        freeSecret(self.allocator, self.authorization);
        freeSecret(self.allocator, self.api_key);
        self.allocator.free(self.base_url);
        self.last_failure_message.deinit(self.allocator);
        self.* = undefined;
    }

    fn chatCompletions(self: *Impl, request: types.ChatRequest) Error!OwnedCompletion {
        var payload = request;
        payload.stream = false;
        payload.stream_options = null;

        const body = try std.json.Stringify.valueAlloc(self.allocator, payload, .{
            .emit_null_optional_fields = false,
        });
        defer self.allocator.free(body);

        var attempt: u8 = 0;
        while (true) : (attempt += 1) {
            const raw = try self.postChat(body, false);
            defer self.allocator.free(raw.bytes);

            if (raw.status.class() == .success) {
                const parsed = std.json.parseFromSlice(types.ChatCompletion, self.allocator, raw.bytes, .{
                    .ignore_unknown_fields = true,
                    .allocate = .alloc_always,
                }) catch return error.InvalidResponse;
                return .{ .parsed = parsed };
            }

            try self.captureFailure(raw);
            if (attempt < self.options.max_retries and types.isRetryable(self.last_failure.kind.?)) {
                try self.sleepBeforeRetry(attempt);
                continue;
            }
            return failureError(self.last_failure.kind.?);
        }
    }

    fn chatCompletionsStream(self: *Impl, request: types.ChatRequest) Error!ChatStream {
        var payload = request;
        payload.stream = true;

        const body = try std.json.Stringify.valueAlloc(self.allocator, payload, .{
            .emit_null_optional_fields = false,
        });
        defer self.allocator.free(body);

        var attempt: u8 = 0;
        while (true) : (attempt += 1) {
            const exchange = try self.allocator.create(Exchange);
            var exchange_owned = true;
            var exchange_live = false;
            errdefer if (exchange_owned) {
                if (exchange_live) exchange.deinit();
                self.allocator.destroy(exchange);
            };
            try self.openChat(body, exchange);
            exchange_live = true;
            if (exchange.response.head.status.class() == .success) {
                self.timeout_io.armIdle(self.options.timeouts.idle);
                exchange_owned = false;
                return ChatStream.init(@ptrCast(self), exchange);
            }

            const raw = try self.readOpenBody(exchange);
            defer self.allocator.free(raw.bytes);
            exchange.deinit();
            self.allocator.destroy(exchange);
            exchange_owned = false;

            try self.captureFailure(raw);
            if (attempt < self.options.max_retries and types.isRetryable(self.last_failure.kind.?)) {
                try self.sleepBeforeRetry(attempt);
                continue;
            }
            return failureError(self.last_failure.kind.?);
        }
    }

    fn postChat(self: *Impl, body: []const u8, streaming: bool) Error!RawResponse {
        var exchange: Exchange = undefined;
        try self.openChat(body, &exchange);
        defer exchange.deinit();
        _ = streaming;
        return self.readOpenBody(&exchange);
    }

    fn openChat(self: *Impl, body: []const u8, exchange: *Exchange) Error!void {
        self.syncIo();
        self.timeout_io.reset();
        self.timeout_io.armConnect(self.options.timeouts.connect);
        self.timeout_io.armDeadline(self.options.timeouts.request);
        self.syncIo();

        const url = try std.fmt.allocPrint(self.allocator, "{s}{s}", .{
            self.base_url,
            types.chat_completions_path,
        });
        defer self.allocator.free(url);

        const uri = try std.Uri.parse(url);
        var request = self.http.request(.POST, uri, .{
            .redirect_behavior = .unhandled,
            .headers = .{
                .authorization = .{ .override = self.authorization },
                .accept_encoding = .{ .override = "identity" },
                .content_type = .{ .override = "application/json" },
                .user_agent = .{ .override = self.options.user_agent },
            },
            .extra_headers = &.{
                .{ .name = "Accept", .value = "application/json" },
            },
        }) catch |err| return self.mapTransportError(err);
        errdefer request.deinit();

        const body_mut = try self.allocator.dupe(u8, body);
        defer self.allocator.free(body_mut);
        request.sendBodyComplete(body_mut) catch |err| return self.mapTransportError(err);

        var redirect_buffer: [8 * 1024]u8 = undefined;
        const response = request.receiveHead(&redirect_buffer) catch |err| return self.mapTransportError(err);
        exchange.* = .{
            .request = request,
            .response = response,
        };
        exchange.response.request = &exchange.request;
    }

    fn readOpenBody(self: *Impl, exchange: *Exchange) Error!RawResponse {
        const status = exchange.response.head.status;
        const retry_after_seconds = parseRetryAfter(exchange.response.head);
        var transfer_buffer: [4096]u8 = undefined;
        const reader = exchange.response.reader(&transfer_buffer);
        var body: Io.Writer.Allocating = .init(self.allocator);
        errdefer body.deinit();

        var total: usize = 0;
        var chunk: [4096]u8 = undefined;
        while (true) {
            const n = reader.readSliceShort(&chunk) catch |err| return self.mapTransportError(err);
            if (n == 0) break;
            total += n;
            if (total > self.options.max_response_bytes) return error.ResponseTooLarge;
            try body.writer.writeAll(chunk[0..n]);
        }

        return .{
            .status = status,
            .retry_after_seconds = retry_after_seconds,
            .bytes = try body.toOwnedSlice(),
        };
    }

    fn captureFailure(self: *Impl, raw: RawResponse) Error!void {
        const kind = types.classifyStatus(raw.status) orelse .http_error;
        self.last_failure_message.clearRetainingCapacity();

        var message: []const u8 = "";
        var parsed = std.json.parseFromSlice(types.ApiErrorEnvelope, self.allocator, raw.bytes, .{
            .ignore_unknown_fields = true,
            .allocate = .alloc_always,
        }) catch null;
        defer if (parsed) |*p| p.deinit();
        if (parsed) |p| message = p.value.@"error".message;

        const redacted = try redactSecret(self.allocator, message, self.api_key);
        defer self.allocator.free(redacted);
        try self.last_failure_message.appendSlice(self.allocator, redacted);

        self.last_failure = .{
            .status = @backingInt(raw.status),
            .kind = kind,
            .retry_after_seconds = raw.retry_after_seconds,
            .message = self.last_failure_message.items,
        };
    }

    fn sleepBeforeRetry(self: *Impl, attempt: u8) Error!void {
        const delay = retryDelay(self.options, self.last_failure.retry_after_seconds, attempt);
        Io.sleep(self.inner_io, delay, .awake) catch |err| return err;
    }

    fn mapTransportError(self: *Impl, err: anytype) Error {
        if (self.timeout_io.timed_out or err == error.Timeout or err == error.ConnectionTimedOut) {
            return error.Timeout;
        }
        return err;
    }
};

fn asImpl(client: *Client) *Impl {
    return @ptrCast(@alignCast(client));
}

fn asImplConst(client: *const Client) *const Impl {
    return @ptrCast(@alignCast(client));
}

/// Opaque DeepSeek client. The API key and Authorization header stay private.
pub const Client = opaque {
    pub fn init(
        allocator: Allocator,
        io: Io,
        environ: std.process.Environ,
        options: Options,
    ) InitError!*Client {
        const impl = try allocator.create(Impl);
        errdefer allocator.destroy(impl);
        impl.* = try Impl.init(allocator, io, environ, options);
        return @ptrCast(impl);
    }

    pub fn deinit(self: *Client) void {
        const impl = asImpl(self);
        const allocator = impl.allocator;
        impl.deinit();
        allocator.destroy(impl);
    }

    pub fn lastFailure(self: *const Client) Failure {
        return asImplConst(self).last_failure;
    }

    pub fn chatCompletions(self: *Client, request: types.ChatRequest) Error!OwnedCompletion {
        return asImpl(self).chatCompletions(request);
    }

    pub fn chatCompletionsStream(self: *Client, request: types.ChatRequest) Error!ChatStream {
        return asImpl(self).chatCompletionsStream(request);
    }
};

pub const ChatStream = struct {
    client: *Client,
    exchange: *Exchange,
    parser: sse.Parser,
    transfer_buffer: []u8,
    body_reader: ?*Io.Reader = null,
    pending_chunk: ?std.json.Parsed(types.ChatCompletionChunk) = null,
    finished: bool = false,
    saw_done: bool = false,

    fn init(client: *Client, exchange: *Exchange) ChatStream {
        return .{
            .client = client,
            .exchange = exchange,
            .parser = sse.Parser.init(asImpl(client).allocator),
            .transfer_buffer = asImpl(client).allocator.alloc(u8, 4096) catch &.{},
        };
    }

    pub fn deinit(self: *ChatStream) void {
        if (self.pending_chunk) |*chunk| chunk.deinit();
        self.parser.deinit();
        if (self.transfer_buffer.len > 0) asImpl(self.client).allocator.free(self.transfer_buffer);
        self.exchange.deinit();
        asImpl(self.client).allocator.destroy(self.exchange);
        asImpl(self.client).timeout_io.reset();
        self.* = undefined;
    }

    /// Return the next parsed completion chunk. `null` means the stream ended
    /// with `data: [DONE]`.
    pub fn next(self: *ChatStream) Error!?types.ChatCompletionChunk {
        if (self.pending_chunk) |*chunk| chunk.deinit();
        self.pending_chunk = null;
        if (self.finished) return null;
        if (self.transfer_buffer.len == 0) return error.OutOfMemory;

        const reader = self.body_reader orelse blk: {
            const created = self.exchange.response.reader(self.transfer_buffer);
            self.body_reader = created;
            break :blk created;
        };
        while (true) {
            if (try self.parser.next()) |event| {
                if (std.mem.eql(u8, event.data, "[DONE]")) {
                    self.saw_done = true;
                    self.finished = true;
                    return null;
                }
                const parsed = std.json.parseFromSlice(
                    types.ChatCompletionChunk,
                    asImpl(self.client).allocator,
                    event.data,
                    .{ .ignore_unknown_fields = true, .allocate = .alloc_always },
                ) catch return error.InvalidResponse;
                self.pending_chunk = parsed;
                return parsed.value;
            }

            var buf: [1024]u8 = undefined;
            const n = reader.readSliceShort(&buf) catch |err| return asImpl(self.client).mapTransportError(err);
            if (n == 0) {
                if (!self.saw_done) return error.StreamTruncated;
                self.finished = true;
                return null;
            }
            try self.parser.feed(buf[0..n]);
        }
    }
};

const Exchange = struct {
    request: std.http.Client.Request,
    response: std.http.Client.Response,

    fn deinit(self: *Exchange) void {
        self.request.deinit();
        self.* = undefined;
    }
};

const RawResponse = struct {
    status: std.http.Status,
    retry_after_seconds: ?u64,
    bytes: []u8,
};

pub fn loadApiKey(allocator: Allocator, environ: std.process.Environ) InitError![]u8 {
    const raw = environ.getAlloc(allocator, types.api_key_env_name) catch |err| switch (err) {
        error.EnvironmentVariableMissing => return error.MissingApiKey,
        else => |e| return e,
    };
    errdefer freeSecret(allocator, raw);

    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len == 0) return error.EmptyApiKey;
    if (trimmed.ptr == raw.ptr and trimmed.len == raw.len) return raw;

    const owned = try allocator.dupe(u8, trimmed);
    freeSecret(allocator, raw);
    return owned;
}

fn freeSecret(allocator: Allocator, bytes: []u8) void {
    secureZero(bytes);
    allocator.free(bytes);
}

fn secureZero(bytes: []u8) void {
    const volatile_bytes: []volatile u8 = @volatileCast(bytes);
    std.crypto.secureZero(u8, volatile_bytes);
}

fn trimTrailingSlash(url: []const u8) []const u8 {
    return std.mem.trimEnd(u8, url, "/");
}

fn parseRetryAfter(head: std.http.Client.Response.Head) ?u64 {
    var it = head.iterateHeaders();
    while (it.next()) |header| {
        if (!std.ascii.eqlIgnoreCase(header.name, "retry-after")) continue;
        const trimmed = std.mem.trim(u8, header.value, " \t");
        return std.fmt.parseInt(u64, trimmed, 10) catch null;
    }
    return null;
}

fn retryDelay(options: Options, retry_after_seconds: ?u64, attempt: u8) Io.Duration {
    if (retry_after_seconds) |seconds| {
        const capped = @min(seconds, @as(u64, @intCast(options.max_retry_backoff.toSeconds())));
        return timeout_mod.ClockNs.durationSeconds(capped);
    }
    const shift: u6 = @intCast(@min(attempt, 6));
    const scaled_ms = @as(u64, @intCast(options.retry_backoff.toMilliseconds())) << shift;
    const max_ms = @as(u64, @intCast(options.max_retry_backoff.toMilliseconds()));
    return timeout_mod.ClockNs.durationMs(@min(scaled_ms, max_ms));
}

fn failureError(kind: types.FailureKind) Error {
    return switch (kind) {
        .rate_limited => error.RateLimited,
        .server_error => error.ServerError,
        .unauthorized => error.Unauthorized,
        .insufficient_balance => error.InsufficientBalance,
        .invalid_request => error.InvalidRequest,
        .http_error => error.HttpError,
    };
}

fn redactSecret(allocator: Allocator, text: []const u8, secret: []const u8) Allocator.Error![]u8 {
    if (secret.len == 0 or std.mem.indexOf(u8, text, secret) == null) {
        return allocator.dupe(u8, text);
    }
    return std.mem.replaceOwned(u8, allocator, text, secret, "[redacted]");
}

const testing = std.testing;

fn testEnviron(comptime entry: ?[:0]const u8) std.process.Environ {
    const slice: [:null]const ?[*:0]const u8 = if (entry) |value| blk: {
        const Holder = struct {
            var entries: [1:null]?[*:0]const u8 = .{undefined};
        };
        Holder.entries[0] = value.ptr;
        break :blk &Holder.entries;
    } else blk: {
        const Holder = struct {
            var entries: [0:null]?[*:0]const u8 = .{};
        };
        break :blk &Holder.entries;
    };
    return .{ .block = .{ .slice = slice } };
}

test "loadApiKey reads DEEPSEEK_API_KEY and rejects missing or empty values" {
    const environ = testEnviron("DEEPSEEK_API_KEY=unit-test-key");
    const key = try loadApiKey(testing.allocator, environ);
    defer freeSecret(testing.allocator, key);
    try testing.expectEqualStrings("unit-test-key", key);

    try testing.expectError(error.MissingApiKey, loadApiKey(testing.allocator, testEnviron(null)));
    try testing.expectError(error.EmptyApiKey, loadApiKey(testing.allocator, testEnviron("DEEPSEEK_API_KEY=")));
    try testing.expectError(error.EmptyApiKey, loadApiKey(testing.allocator, testEnviron("DEEPSEEK_API_KEY=   ")));
}

test "retry delay honors Retry-After and caps exponential backoff" {
    const options: Options = .{
        .retry_backoff = timeout_mod.ClockNs.durationMs(200),
        .max_retry_backoff = timeout_mod.ClockNs.durationSeconds(2),
    };
    try testing.expectEqual(@as(i64, 0), retryDelay(options, 0, 0).toMilliseconds());
    try testing.expectEqual(@as(i64, 2000), retryDelay(options, 9, 0).toMilliseconds());
    try testing.expectEqual(@as(i64, 200), retryDelay(options, null, 0).toMilliseconds());
    try testing.expectEqual(@as(i64, 400), retryDelay(options, null, 1).toMilliseconds());
    try testing.expectEqual(@as(i64, 2000), retryDelay(options, null, 5).toMilliseconds());
}

test "redactSecret removes the API key from diagnostic text" {
    const redacted = try redactSecret(testing.allocator, "bad key unit-test-key leaked", "unit-test-key");
    defer testing.allocator.free(redacted);
    try testing.expectEqualStrings("bad key [redacted] leaked", redacted);
    try testing.expect(std.mem.indexOf(u8, redacted, "unit-test-key") == null);
}

test "redactSecret replaces every occurrence and leaves unrelated text" {
    const once = try redactSecret(testing.allocator, "no secret here", "unit-test-key");
    defer testing.allocator.free(once);
    try testing.expectEqualStrings("no secret here", once);

    const twice = try redactSecret(
        testing.allocator,
        "unit-test-key and again unit-test-key",
        "unit-test-key",
    );
    defer testing.allocator.free(twice);
    try testing.expectEqualStrings("[redacted] and again [redacted]", twice);
    try testing.expect(std.mem.indexOf(u8, twice, "unit-test-key") == null);

    const empty = try redactSecret(testing.allocator, "unit-test-key", "");
    defer testing.allocator.free(empty);
    try testing.expectEqualStrings("unit-test-key", empty);
}

test "retry delay ignores a missing Retry-After and caps large values" {
    const options: Options = .{
        .retry_backoff = timeout_mod.ClockNs.durationMs(100),
        .max_retry_backoff = timeout_mod.ClockNs.durationMs(250),
    };
    try testing.expectEqual(@as(i64, 100), retryDelay(options, null, 0).toMilliseconds());
    try testing.expectEqual(@as(i64, 200), retryDelay(options, null, 1).toMilliseconds());
    try testing.expectEqual(@as(i64, 250), retryDelay(options, null, 3).toMilliseconds());
    try testing.expectEqual(@as(i64, 0), retryDelay(options, 0, 4).toMilliseconds());
}

const MockResponse = struct {
    status: std.http.Status = .ok,
    body: []const u8,
    content_type: []const u8 = "application/json",
    retry_after: ?[]const u8 = null,
    stream_bytes: bool = false,
    hang_before_headers: bool = false,
    hang_after_headers: bool = false,
};

const MockServer = struct {
    io: Io,
    server: Io.net.Server,
    thread: ?std.Thread = null,
    responses: []const MockResponse,
    handled: std.atomic.Value(usize) = .init(0),
    saw_authorization: std.atomic.Value(bool) = .init(false),
    saw_tools: std.atomic.Value(bool) = .init(false),
    saw_json_object: std.atomic.Value(bool) = .init(false),
    stop: std.atomic.Value(bool) = .init(false),

    fn start(io: Io, responses: []const MockResponse) !MockServer {
        const address = try Io.net.IpAddress.parse("127.0.0.1", 0);
        var server = try address.listen(io, .{ .reuse_address = true });
        errdefer server.deinit(io);
        return .{
            .io = io,
            .server = server,
            .responses = responses,
        };
    }

    fn port(self: *const MockServer) u16 {
        return self.server.socket.address.getPort();
    }

    fn spawn(self: *MockServer) !void {
        self.thread = try std.Thread.spawn(.{}, serveLoop, .{self});
    }

    fn deinit(self: *MockServer) void {
        self.stop.store(true, .seq_cst);
        // Unblock accept by connecting to ourselves if the worker is waiting.
        if (self.thread) |thread| {
            const addr = Io.net.IpAddress.parse("127.0.0.1", self.port()) catch null;
            if (addr) |parsed| {
                if (parsed.connect(self.io, .{ .mode = .stream })) |stream| {
                    stream.close(self.io);
                } else |_| {}
            }
            thread.join();
        }
        self.server.deinit(self.io);
        self.* = undefined;
    }
};

fn serveLoop(mock: *MockServer) void {
    while (!mock.stop.load(.seq_cst)) {
        const stream = mock.server.accept(mock.io) catch return;
        defer stream.close(mock.io);
        if (mock.stop.load(.seq_cst)) return;
        handleConnection(mock, stream) catch {};
    }
}

fn handleConnection(mock: *MockServer, stream: Io.net.Stream) !void {
    var recv_buffer: [8192]u8 = undefined;
    var send_buffer: [8192]u8 = undefined;
    var reader = stream.reader(mock.io, &recv_buffer);
    var writer = stream.writer(mock.io, &send_buffer);
    var http_server = std.http.Server.init(&reader.interface, &writer.interface);

    var request = try http_server.receiveHead();
    var headers = request.iterateHeaders();
    while (headers.next()) |header| {
        if (std.ascii.eqlIgnoreCase(header.name, "authorization")) {
            mock.saw_authorization.store(true, .seq_cst);
        }
    }

    var body_buffer: [4096]u8 = undefined;
    const body_reader = try request.readerExpectContinue(&body_buffer);
    var request_body: [4096]u8 = undefined;
    const body_len = try body_reader.readSliceShort(&request_body);
    const body_slice = request_body[0..body_len];
    if (std.mem.indexOf(u8, body_slice, "\"tools\"") != null) {
        mock.saw_tools.store(true, .seq_cst);
    }
    if (std.mem.indexOf(u8, body_slice, "\"json_object\"") != null) {
        mock.saw_json_object.store(true, .seq_cst);
    }
    _ = try body_reader.discardRemaining();

    const index = mock.handled.fetchAdd(1, .seq_cst);
    const response = mock.responses[@min(index, mock.responses.len - 1)];

    if (response.hang_before_headers) {
        while (!mock.stop.load(.seq_cst)) {
            Io.sleep(mock.io, timeout_mod.ClockNs.durationMs(20), .awake) catch return;
        }
        return;
    }

    var extra: [2]std.http.Header = undefined;
    var extra_len: usize = 0;
    extra[extra_len] = .{ .name = "content-type", .value = response.content_type };
    extra_len += 1;
    if (response.retry_after) |value| {
        extra[extra_len] = .{ .name = "retry-after", .value = value };
        extra_len += 1;
    }

    if (response.stream_bytes or response.hang_after_headers) {
        var body_writer = try request.respondStreaming(&.{}, .{
            .respond_options = .{
                .status = response.status,
                .extra_headers = extra[0..extra_len],
                .keep_alive = false,
            },
        });
        try body_writer.flush();
        if (response.hang_after_headers) {
            while (!mock.stop.load(.seq_cst)) {
                Io.sleep(mock.io, timeout_mod.ClockNs.durationMs(20), .awake) catch return;
            }
            return;
        }
        for (response.body) |byte| {
            try body_writer.writer.writeAll(&.{byte});
            try body_writer.flush();
        }
        try body_writer.end();
        return;
    }

    try request.respond(response.body, .{
        .status = response.status,
        .extra_headers = extra[0..extra_len],
        .keep_alive = false,
    });
}

fn mockUrl(mock: *MockServer) ![]u8 {
    return std.fmt.allocPrint(testing.allocator, "http://127.0.0.1:{d}", .{mock.port()});
}

fn testClient(url: []const u8, options: Options) !*Client {
    var opts = options;
    opts.base_url = url;
    return Client.init(
        testing.allocator,
        testing.io,
        testEnviron("DEEPSEEK_API_KEY=unit-test-key"),
        opts,
    );
}

test "chatCompletions posts JSON and parses a successful response" {
    var mock = try MockServer.start(testing.io, &.{.{ .body = fixtures.completion }});
    defer mock.deinit();
    try mock.spawn();

    const url = try mockUrl(&mock);
    defer testing.allocator.free(url);
    var client = try testClient(url, .{});
    defer client.deinit();

    var completion = try client.chatCompletions(.{
        .messages = &.{.{ .role = .user, .content = "ping" }},
        .thinking = .{ .type = .disabled },
    });
    defer completion.deinit();

    try testing.expect(mock.saw_authorization.load(.seq_cst));
    try testing.expectEqualStrings("pong", completion.value().choices[0].message.content.?);
}

test "HTTP 429 is retried and then surfaced as RateLimited" {
    var mock = try MockServer.start(testing.io, &.{
        .{ .status = .too_many_requests, .body = fixtures.rate_limit, .retry_after = "0" },
        .{ .status = .too_many_requests, .body = fixtures.rate_limit, .retry_after = "0" },
        .{ .status = .too_many_requests, .body = fixtures.rate_limit, .retry_after = "0" },
    });
    defer mock.deinit();
    try mock.spawn();

    const url = try mockUrl(&mock);
    defer testing.allocator.free(url);
    var client = try testClient(url, .{ .max_retries = 2 });
    defer client.deinit();

    try testing.expectError(error.RateLimited, client.chatCompletions(.{
        .messages = &.{.{ .role = .user, .content = "ping" }},
    }));
    try testing.expectEqual(@as(u16, 429), client.lastFailure().status);
    try testing.expectEqual(types.FailureKind.rate_limited, client.lastFailure().kind.?);
    try testing.expectEqual(@as(usize, 3), mock.handled.load(.seq_cst));
}

test "HTTP 429 followed by success returns the completion" {
    const ok =
        \\{"id":"cmpl-retry","choices":[{"index":0,"finish_reason":"stop","message":{"role":"assistant","content":"ok"}}]}
    ;
    var mock = try MockServer.start(testing.io, &.{
        .{ .status = .too_many_requests, .body = "{\"error\":{\"message\":\"slow down\"}}", .retry_after = "0" },
        .{ .body = ok },
    });
    defer mock.deinit();
    try mock.spawn();

    const url = try mockUrl(&mock);
    defer testing.allocator.free(url);
    var client = try testClient(url, .{ .max_retries = 2 });
    defer client.deinit();

    var completion = try client.chatCompletions(.{
        .messages = &.{.{ .role = .user, .content = "ping" }},
    });
    defer completion.deinit();
    try testing.expectEqualStrings("ok", completion.value().choices[0].message.content.?);
}

test "HTTP 503 is retried and then surfaced as ServerError" {
    var mock = try MockServer.start(testing.io, &.{
        .{ .status = .service_unavailable, .body = "{\"error\":{\"message\":\"overloaded\"}}" },
        .{ .status = .internal_server_error, .body = "{\"error\":{\"message\":\"boom\"}}" },
        .{ .status = .bad_gateway, .body = "{\"error\":{\"message\":\"gateway\"}}" },
    });
    defer mock.deinit();
    try mock.spawn();

    const url = try mockUrl(&mock);
    defer testing.allocator.free(url);
    var client = try testClient(url, .{
        .max_retries = 2,
        .retry_backoff = timeout_mod.ClockNs.durationMs(1),
    });
    defer client.deinit();

    try testing.expectError(error.ServerError, client.chatCompletions(.{
        .messages = &.{.{ .role = .user, .content = "ping" }},
    }));
    try testing.expectEqual(types.FailureKind.server_error, client.lastFailure().kind.?);
    try testing.expectEqual(@as(usize, 3), mock.handled.load(.seq_cst));
}

test "HTTP 401 is not retried" {
    var mock = try MockServer.start(testing.io, &.{
        .{ .status = .unauthorized, .body = "{\"error\":{\"message\":\"bad key unit-test-key\"}}" },
        .{ .body = "{\"id\":\"should-not-run\",\"choices\":[]}" },
    });
    defer mock.deinit();
    try mock.spawn();

    const url = try mockUrl(&mock);
    defer testing.allocator.free(url);
    var client = try testClient(url, .{ .max_retries = 2 });
    defer client.deinit();

    try testing.expectError(error.Unauthorized, client.chatCompletions(.{
        .messages = &.{.{ .role = .user, .content = "ping" }},
    }));
    try testing.expectEqual(@as(usize, 1), mock.handled.load(.seq_cst));
    try testing.expect(std.mem.indexOf(u8, client.lastFailure().message, "unit-test-key") == null);
    try testing.expect(std.mem.indexOf(u8, client.lastFailure().message, "[redacted]") != null);
}

test "streaming parser accepts one-byte HTTP chunks and keep-alive comments" {
    var mock = try MockServer.start(testing.io, &.{.{
        .body = fixtures.sse_completion,
        .content_type = "text/event-stream",
        .stream_bytes = true,
    }});
    defer mock.deinit();
    try mock.spawn();

    const url = try mockUrl(&mock);
    defer testing.allocator.free(url);
    var client = try testClient(url, .{});
    defer client.deinit();

    var stream = try client.chatCompletionsStream(.{
        .messages = &.{.{ .role = .user, .content = "ping" }},
        .thinking = .{ .type = .disabled },
    });
    defer stream.deinit();

    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(testing.allocator);
    var saw_usage = false;
    while (try stream.next()) |chunk| {
        if (chunk.choices.len > 0) {
            if (chunk.choices[0].delta.content) |piece| try text.appendSlice(testing.allocator, piece);
        }
        if (chunk.usage) |usage| {
            saw_usage = usage.total_tokens == 3;
        }
    }
    try testing.expectEqualStrings("Hello", text.items);
    try testing.expect(saw_usage);
}

test "request timeout fires when the server accepts and never responds" {
    var mock = try MockServer.start(testing.io, &.{.{
        .body = "",
        .hang_before_headers = true,
    }});
    defer mock.deinit();
    try mock.spawn();

    const url = try mockUrl(&mock);
    defer testing.allocator.free(url);
    var client = try testClient(url, .{
        .timeouts = .{
            .connect = timeout_mod.ClockNs.durationMs(500),
            .request = timeout_mod.ClockNs.durationMs(200),
            .idle = timeout_mod.ClockNs.durationMs(200),
        },
        .max_retries = 0,
    });
    defer client.deinit();

    try testing.expectError(error.Timeout, client.chatCompletions(.{
        .messages = &.{.{ .role = .user, .content = "ping" }},
    }));
}

test "stream idle timeout fires when the body stalls" {
    var mock = try MockServer.start(testing.io, &.{.{
        .body = "",
        .content_type = "text/event-stream",
        .hang_after_headers = true,
    }});
    defer mock.deinit();
    try mock.spawn();

    const url = try mockUrl(&mock);
    defer testing.allocator.free(url);
    var client = try testClient(url, .{
        .timeouts = .{
            .connect = timeout_mod.ClockNs.durationMs(500),
            .request = timeout_mod.ClockNs.durationSeconds(2),
            .idle = timeout_mod.ClockNs.durationMs(200),
        },
        .max_retries = 0,
    });
    defer client.deinit();

    var stream = try client.chatCompletionsStream(.{
        .messages = &.{.{ .role = .user, .content = "ping" }},
    });
    defer stream.deinit();

    try testing.expectError(error.Timeout, stream.next());
}

test "chatCompletions sends tools and parses tool_calls" {
    var mock = try MockServer.start(testing.io, &.{.{ .body = fixtures.tool_calls }});
    defer mock.deinit();
    try mock.spawn();

    const url = try mockUrl(&mock);
    defer testing.allocator.free(url);
    var client = try testClient(url, .{});
    defer client.deinit();

    var schema = try std.json.parseFromSlice(std.json.Value, testing.allocator,
        \\{"type":"object"}
    , .{});
    defer schema.deinit();

    var completion = try client.chatCompletions(.{
        .messages = &.{.{ .role = .user, .content = "lookup" }},
        .thinking = .{ .type = .disabled },
        .tools = &.{.{ .function = .{ .name = "lookup", .parameters = schema.value } }},
        .tool_choice = .auto,
    });
    defer completion.deinit();

    try testing.expect(mock.saw_tools.load(.seq_cst));
    try testing.expectEqualStrings("tool_calls", completion.value().choices[0].finish_reason.?);
    try testing.expectEqualStrings("lookup", completion.value().choices[0].message.tool_calls[0].function.name);
}

test "chatCompletions json_object content parses as structured JSON" {
    const body =
        \\{"id":"cmpl-json","choices":[{"index":0,"finish_reason":"stop","message":{"role":"assistant","content":"{\"answer\":\"yes\"}"}}]}
    ;
    var mock = try MockServer.start(testing.io, &.{.{ .body = body }});
    defer mock.deinit();
    try mock.spawn();

    const url = try mockUrl(&mock);
    defer testing.allocator.free(url);
    var client = try testClient(url, .{});
    defer client.deinit();

    var completion = try client.chatCompletions(.{
        .messages = &.{.{ .role = .user, .content = "json" }},
        .thinking = .{ .type = .disabled },
        .response_format = .{ .type = .json_object },
    });
    defer completion.deinit();

    try testing.expect(mock.saw_json_object.load(.seq_cst));
    const JsonOut = struct { answer: []const u8 };
    var parsed = try types.parseJsonContent(JsonOut, testing.allocator, completion.value().choices[0].message.content.?);
    defer parsed.deinit();
    try testing.expectEqualStrings("yes", parsed.value.answer);
}

test "streaming tool_calls deltas survive one-byte chunks" {
    const sse_body =
        "data: {\"id\":\"cmpl-t\",\"choices\":[{\"delta\":{\"tool_calls\":[{" ++
        "\"id\":\"call_1\",\"function\":{\"name\":\"lookup\"}}]}}]}\n\n" ++
        "data: {\"id\":\"cmpl-t\",\"choices\":[{\"delta\":{\"tool_calls\":[{" ++
        "\"function\":{\"arguments\":\"{}\"}}]},\"finish_reason\":\"tool_calls\"}]}\n\n" ++
        "data: [DONE]\n\n";

    var mock = try MockServer.start(testing.io, &.{.{
        .body = sse_body,
        .content_type = "text/event-stream",
        .stream_bytes = true,
    }});
    defer mock.deinit();
    try mock.spawn();

    const url = try mockUrl(&mock);
    defer testing.allocator.free(url);
    var client = try testClient(url, .{});
    defer client.deinit();

    var stream = try client.chatCompletionsStream(.{
        .messages = &.{.{ .role = .user, .content = "lookup" }},
        .thinking = .{ .type = .disabled },
        .tools = &.{.{ .function = .{ .name = "lookup" } }},
    });
    defer stream.deinit();

    var saw_name = false;
    var saw_args = false;
    while (try stream.next()) |chunk| {
        if (chunk.choices.len == 0) continue;
        const calls = chunk.choices[0].delta.tool_calls;
        if (calls.len == 0) continue;
        if (std.mem.eql(u8, calls[0].function.name, "lookup")) saw_name = true;
        if (std.mem.eql(u8, calls[0].function.arguments, "{}")) saw_args = true;
    }
    try testing.expect(saw_name);
    try testing.expect(saw_args);
}

test "HTTP 422 is not retried" {
    var mock = try MockServer.start(testing.io, &.{
        .{ .status = .unprocessable_entity, .body = "{\"error\":{\"message\":\"bad field\"}}" },
        .{ .body = "{\"id\":\"should-not-run\",\"choices\":[]}" },
    });
    defer mock.deinit();
    try mock.spawn();

    const url = try mockUrl(&mock);
    defer testing.allocator.free(url);
    var client = try testClient(url, .{ .max_retries = 2 });
    defer client.deinit();

    try testing.expectError(error.InvalidRequest, client.chatCompletions(.{
        .messages = &.{.{ .role = .user, .content = "ping" }},
    }));
    try testing.expectEqual(@as(usize, 1), mock.handled.load(.seq_cst));
}

test "max_retries zero surfaces HTTP 503 without a second attempt" {
    var mock = try MockServer.start(testing.io, &.{
        .{ .status = .service_unavailable, .body = "{\"error\":{\"message\":\"busy\"}}" },
        .{ .body = "{\"id\":\"should-not-run\",\"choices\":[]}" },
    });
    defer mock.deinit();
    try mock.spawn();

    const url = try mockUrl(&mock);
    defer testing.allocator.free(url);
    var client = try testClient(url, .{ .max_retries = 0 });
    defer client.deinit();

    try testing.expectError(error.ServerError, client.chatCompletions(.{
        .messages = &.{.{ .role = .user, .content = "ping" }},
    }));
    try testing.expectEqual(@as(usize, 1), mock.handled.load(.seq_cst));
}

test "HTTP 502 is retried and can succeed" {
    const ok =
        \\{"id":"cmpl-502","choices":[{"index":0,"finish_reason":"stop","message":{"role":"assistant","content":"ok"}}]}
    ;
    var mock = try MockServer.start(testing.io, &.{
        .{ .status = .bad_gateway, .body = "{\"error\":{\"message\":\"gateway\"}}" },
        .{ .body = ok },
    });
    defer mock.deinit();
    try mock.spawn();

    const url = try mockUrl(&mock);
    defer testing.allocator.free(url);
    var client = try testClient(url, .{
        .max_retries = 1,
        .retry_backoff = timeout_mod.ClockNs.durationMs(1),
    });
    defer client.deinit();

    var completion = try client.chatCompletions(.{
        .messages = &.{.{ .role = .user, .content = "ping" }},
    });
    defer completion.deinit();
    try testing.expectEqualStrings("ok", completion.value().choices[0].message.content.?);
    try testing.expectEqual(@as(usize, 2), mock.handled.load(.seq_cst));
}

test "non-numeric Retry-After is ignored" {
    var mock = try MockServer.start(testing.io, &.{
        .{
            .status = .too_many_requests,
            .body = "{\"error\":{\"message\":\"slow down\"}}",
            .retry_after = "soon",
        },
    });
    defer mock.deinit();
    try mock.spawn();

    const url = try mockUrl(&mock);
    defer testing.allocator.free(url);
    var client = try testClient(url, .{ .max_retries = 0 });
    defer client.deinit();

    try testing.expectError(error.RateLimited, client.chatCompletions(.{
        .messages = &.{.{ .role = .user, .content = "ping" }},
    }));
    try testing.expect(client.lastFailure().retry_after_seconds == null);
}

test "request timeout is not retried" {
    var mock = try MockServer.start(testing.io, &.{
        .{ .body = "", .hang_before_headers = true },
        .{ .body = "{\"id\":\"should-not-run\",\"choices\":[]}" },
    });
    defer mock.deinit();
    try mock.spawn();

    const url = try mockUrl(&mock);
    defer testing.allocator.free(url);
    var client = try testClient(url, .{
        .timeouts = .{
            .connect = timeout_mod.ClockNs.durationMs(500),
            .request = timeout_mod.ClockNs.durationMs(200),
            .idle = timeout_mod.ClockNs.durationMs(200),
        },
        .max_retries = 2,
    });
    defer client.deinit();

    try testing.expectError(error.Timeout, client.chatCompletions(.{
        .messages = &.{.{ .role = .user, .content = "ping" }},
    }));
    try testing.expectEqual(@as(usize, 1), mock.handled.load(.seq_cst));
}

test "json_object completion with invalid content fails parseJsonContent" {
    const body =
        \\{"id":"cmpl-bad","choices":[{"index":0,"finish_reason":"stop","message":{"role":"assistant","content":"not-json"}}]}
    ;
    var mock = try MockServer.start(testing.io, &.{.{ .body = body }});
    defer mock.deinit();
    try mock.spawn();

    const url = try mockUrl(&mock);
    defer testing.allocator.free(url);
    var client = try testClient(url, .{});
    defer client.deinit();

    var completion = try client.chatCompletions(.{
        .messages = &.{.{ .role = .user, .content = "json" }},
        .thinking = .{ .type = .disabled },
        .response_format = .{ .type = .json_object },
    });
    defer completion.deinit();

    const JsonOut = struct { answer: []const u8 };
    try testing.expectError(
        error.SyntaxError,
        types.parseJsonContent(JsonOut, testing.allocator, completion.value().choices[0].message.content.?),
    );
}

test "HTTP error diagnostics redact every API key occurrence" {
    var mock = try MockServer.start(testing.io, &.{.{
        .status = .unauthorized,
        .body = "{\"error\":{\"message\":\"unit-test-key leaked unit-test-key\"}}",
    }});
    defer mock.deinit();
    try mock.spawn();

    const url = try mockUrl(&mock);
    defer testing.allocator.free(url);
    var client = try testClient(url, .{ .max_retries = 0 });
    defer client.deinit();

    try testing.expectError(error.Unauthorized, client.chatCompletions(.{
        .messages = &.{.{ .role = .user, .content = "ping" }},
    }));
    try testing.expect(std.mem.indexOf(u8, client.lastFailure().message, "unit-test-key") == null);
    try testing.expectEqualStrings("[redacted] leaked [redacted]", client.lastFailure().message);
}

test "streaming tool-call arguments assemble across one-byte chunks" {
    const sse_body =
        "data: {\"id\":\"cmpl-t\",\"choices\":[{\"delta\":{\"tool_calls\":[{" ++
        "\"index\":0,\"id\":\"call_1\",\"function\":{\"name\":\"lookup\",\"arguments\":\"{\\\"q\\\":\"}}]}}]}\n\n" ++
        "data: {\"id\":\"cmpl-t\",\"choices\":[{\"delta\":{\"tool_calls\":[{" ++
        "\"index\":0,\"function\":{\"arguments\":\"\\\"x\\\"}\"}}]},\"finish_reason\":\"tool_calls\"}]}\n\n" ++
        "data: [DONE]\n\n";

    var mock = try MockServer.start(testing.io, &.{.{
        .body = sse_body,
        .content_type = "text/event-stream",
        .stream_bytes = true,
    }});
    defer mock.deinit();
    try mock.spawn();

    const url = try mockUrl(&mock);
    defer testing.allocator.free(url);
    var client = try testClient(url, .{});
    defer client.deinit();

    var stream = try client.chatCompletionsStream(.{
        .messages = &.{.{ .role = .user, .content = "lookup" }},
        .thinking = .{ .type = .disabled },
        .tools = &.{.{ .function = .{ .name = "lookup" } }},
    });
    defer stream.deinit();

    var assembler = types.ToolCallAssembler.init(testing.allocator);
    defer assembler.deinit();
    while (try stream.next()) |chunk| {
        if (chunk.choices.len == 0) continue;
        for (chunk.choices[0].delta.tool_calls) |delta| try assembler.apply(delta);
    }
    try testing.expectEqual(@as(usize, 1), assembler.calls.items.len);
    try testing.expectEqualStrings("call_1", assembler.calls.items[0].id.items);
    try testing.expectEqualStrings("lookup", assembler.calls.items[0].name.items);
    try testing.expectEqualStrings("{\"q\":\"x\"}", assembler.calls.items[0].arguments.items);
}

test "HTTP 402 is not retried and surfaces InsufficientBalance" {
    var mock = try MockServer.start(testing.io, &.{
        .{
            .status = .payment_required,
            .body = "{\"error\":{\"message\":\"balance unit-test-key empty\"}}",
        },
        .{ .body = fixtures.completion },
    });
    defer mock.deinit();
    try mock.spawn();

    const url = try mockUrl(&mock);
    defer testing.allocator.free(url);
    var client = try testClient(url, .{ .max_retries = 2 });
    defer client.deinit();

    try testing.expectError(error.InsufficientBalance, client.chatCompletions(.{
        .messages = &.{.{ .role = .user, .content = "ping" }},
    }));
    try testing.expectEqual(@as(usize, 1), mock.handled.load(.seq_cst));
    try testing.expectEqual(@as(u16, 402), client.lastFailure().status);
    try testing.expectEqual(types.FailureKind.insufficient_balance, client.lastFailure().kind.?);
    try testing.expect(std.mem.indexOf(u8, client.lastFailure().message, "unit-test-key") == null);
    try testing.expect(std.mem.indexOf(u8, client.lastFailure().message, "[redacted]") != null);
}

test "HTTP 200 with a non-JSON body returns InvalidResponse" {
    var mock = try MockServer.start(testing.io, &.{.{ .body = "not-json" }});
    defer mock.deinit();
    try mock.spawn();

    const url = try mockUrl(&mock);
    defer testing.allocator.free(url);
    var client = try testClient(url, .{});
    defer client.deinit();

    try testing.expectError(error.InvalidResponse, client.chatCompletions(.{
        .messages = &.{.{ .role = .user, .content = "ping" }},
    }));
}

test "HTTP 200 with truncated JSON returns InvalidResponse" {
    var mock = try MockServer.start(testing.io, &.{.{ .body = "{\"id\":\"cmpl-cut\"" }});
    defer mock.deinit();
    try mock.spawn();

    const url = try mockUrl(&mock);
    defer testing.allocator.free(url);
    var client = try testClient(url, .{});
    defer client.deinit();

    try testing.expectError(error.InvalidResponse, client.chatCompletions(.{
        .messages = &.{.{ .role = .user, .content = "ping" }},
    }));
}

test "stream EOF without DONE returns StreamTruncated" {
    const sse_body =
        "data: {\"id\":\"cmpl-s\",\"choices\":[{\"delta\":{\"content\":\"Hel\"}}]}\n\n";
    var mock = try MockServer.start(testing.io, &.{.{
        .body = sse_body,
        .content_type = "text/event-stream",
    }});
    defer mock.deinit();
    try mock.spawn();

    const url = try mockUrl(&mock);
    defer testing.allocator.free(url);
    var client = try testClient(url, .{});
    defer client.deinit();

    var stream = try client.chatCompletionsStream(.{
        .messages = &.{.{ .role = .user, .content = "ping" }},
        .thinking = .{ .type = .disabled },
    });
    defer stream.deinit();

    const first = (try stream.next()).?;
    try testing.expectEqualStrings("Hel", first.choices[0].delta.content.?);
    try testing.expectError(error.StreamTruncated, stream.next());
}

test "oversized completion body returns ResponseTooLarge" {
    var mock = try MockServer.start(testing.io, &.{.{ .body = fixtures.completion }});
    defer mock.deinit();
    try mock.spawn();

    const url = try mockUrl(&mock);
    defer testing.allocator.free(url);
    var client = try testClient(url, .{ .max_response_bytes = 16 });
    defer client.deinit();

    try testing.expectError(error.ResponseTooLarge, client.chatCompletions(.{
        .messages = &.{.{ .role = .user, .content = "ping" }},
    }));
}

test "streamed HTTP 401 returns Unauthorized without allocator panic" {
    var mock = try MockServer.start(testing.io, &.{.{
        .status = .unauthorized,
        .body = "{\"error\":{\"message\":\"bad key\"}}",
    }});
    defer mock.deinit();
    try mock.spawn();

    const url = try mockUrl(&mock);
    defer testing.allocator.free(url);
    var client = try testClient(url, .{ .max_retries = 0 });
    defer client.deinit();

    try testing.expectError(error.Unauthorized, client.chatCompletionsStream(.{
        .messages = &.{.{ .role = .user, .content = "ping" }},
    }));
    try testing.expectEqual(@as(u16, 401), client.lastFailure().status);
    try testing.expectEqual(types.FailureKind.unauthorized, client.lastFailure().kind.?);
    try testing.expectEqual(@as(usize, 1), mock.handled.load(.seq_cst));
}
