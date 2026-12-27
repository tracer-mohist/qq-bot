//! Webhook callback handling and a small HTTP server.
//!
//! TLS is expected to terminate in a reverse proxy. Default logs record opcode
//! and event type only.

const std = @import("std");
const sign = @import("sign.zig");
const event = @import("event.zig");

const log = std.log.scoped(.qq_api_webhook);

pub const max_body_bytes = 1024 * 1024;
pub const default_max_skew_seconds: i64 = 300;

pub const Handler = *const fn (ctx: ?*anyopaque, parsed: *event.ParsedEvent) bool;

pub const Config = struct {
    secret: []const u8,
    app_id: ?[]const u8 = null,
    max_skew_seconds: i64 = default_max_skew_seconds,
    handler: ?Handler = null,
    handler_ctx: ?*anyopaque = null,
};

pub const Request = struct {
    signature_hex: ?[]const u8 = null,
    timestamp: ?[]const u8 = null,
    app_id: ?[]const u8 = null,
    body: []const u8,
};

pub const Response = struct {
    status: std.http.Status,
    body: []u8,

    pub fn deinit(self: *Response, allocator: std.mem.Allocator) void {
        allocator.free(self.body);
        self.* = undefined;
    }
};

pub fn handle(allocator: std.mem.Allocator, io: std.Io, config: Config, req: Request) !Response {
    if (req.signature_hex != null or req.timestamp != null) {
        try verifyRequest(io, config, req);
    }

    if (config.app_id) |expected| {
        if (req.app_id) |got| {
            if (!std.mem.eql(u8, expected, got)) {
                return jsonResponse(allocator, .unauthorized, "{\"error\":\"app_id_mismatch\"}");
            }
        }
    }

    var payload = event.parsePayload(allocator, req.body) catch {
        log.warn("webhook payload parse failed", .{});
        return jsonResponse(allocator, .bad_request, "{\"error\":\"invalid_payload\"}");
    };
    defer payload.deinit();

    const op: event.Opcode = @fromBackingInt(@intCast(payload.payload.op));
    switch (op) {
        .http_callback_validation => return handleValidation(allocator, config, payload),
        .heartbeat => return handleHeartbeat(allocator, payload),
        .dispatch => {
            if (req.signature_hex == null or req.timestamp == null) {
                return jsonResponse(allocator, .unauthorized, "{\"error\":\"missing_signature\"}");
            }
            return handleDispatch(allocator, config, payload, req.body);
        },
        else => {
            log.info("ignored webhook opcode {d}", .{payload.payload.op});
            return jsonResponse(allocator, .ok, "{\"op\":12,\"d\":0}");
        },
    }
}

fn verifyRequest(io: std.Io, config: Config, req: Request) !void {
    const signature_hex = req.signature_hex orelse return error.MissingSignature;
    const timestamp = req.timestamp orelse return error.MissingSignature;
    if (config.max_skew_seconds > 0) {
        const ts = std.fmt.parseInt(i64, timestamp, 10) catch return error.InvalidTimestamp;
        const now = std.Io.Timestamp.now(io, .real).toSeconds();
        const skew = if (now >= ts) now - ts else ts - now;
        if (skew > config.max_skew_seconds) return error.TimestampSkew;
    }
    try sign.verify(config.secret, timestamp, req.body, signature_hex);
}

fn handleValidation(allocator: std.mem.Allocator, config: Config, payload: event.ParsedPayload) !Response {
    const parsed = event.parseValidation(payload.arena.allocator(), payload.payload.d) catch {
        return jsonResponse(allocator, .bad_request, "{\"error\":\"invalid_validation\"}");
    };
    var hex: [sign.signature_hex_length]u8 = undefined;
    try sign.signValidation(config.secret, parsed.event_ts, parsed.plain_token, &hex);

    var writer: std.Io.Writer.Allocating = .init(allocator);
    errdefer writer.deinit();
    try std.json.Stringify.value(.{
        .plain_token = parsed.plain_token,
        .signature = @as([]const u8, &hex),
    }, .{}, &writer.writer);
    return .{ .status = .ok, .body = try writer.toOwnedSlice() };
}

fn handleHeartbeat(allocator: std.mem.Allocator, payload: event.ParsedPayload) !Response {
    const seq: i64 = switch (payload.payload.d) {
        .integer => |n| n,
        else => 0,
    };
    var writer: std.Io.Writer.Allocating = .init(allocator);
    errdefer writer.deinit();
    try writer.writer.print("{{\"op\":11,\"d\":{d}}}", .{seq});
    return .{ .status = .ok, .body = try writer.toOwnedSlice() };
}

fn handleDispatch(
    allocator: std.mem.Allocator,
    config: Config,
    payload: event.ParsedPayload,
    raw: []const u8,
) !Response {
    var parsed_event = event.parseEvent(allocator, raw) catch {
        log.warn("dispatch parse failed", .{});
        return jsonResponse(allocator, .ok, "{\"op\":12,\"d\":1}");
    };
    defer parsed_event.deinit();

    const type_name = payload.payload.t orelse "unknown";
    log.info("dispatch event {s}", .{type_name});

    var ok = true;
    if (config.handler) |handler| {
        ok = handler(config.handler_ctx, &parsed_event);
    }
    if (ok) {
        return jsonResponse(allocator, .ok, "{\"op\":12,\"d\":0}");
    }
    return jsonResponse(allocator, .ok, "{\"op\":12,\"d\":1}");
}

fn jsonResponse(allocator: std.mem.Allocator, status: std.http.Status, body: []const u8) !Response {
    return .{ .status = status, .body = try allocator.dupe(u8, body) };
}

pub const Server = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    config: Config,
    net: std.Io.net.Server,
    stop_flag: std.atomic.Value(bool) = .init(false),

    pub fn listen(allocator: std.mem.Allocator, io: std.Io, config: Config, address: []const u8, listen_port: u16) !Server {
        const addr = try std.Io.net.IpAddress.parseIp4(address, listen_port);
        return .{
            .allocator = allocator,
            .io = io,
            .config = config,
            .net = try addr.listen(io, .{ .reuse_address = true }),
        };
    }

    pub fn port(self: *const Server) u16 {
        return self.net.socket.address.getPort();
    }

    pub fn stop(self: *Server) void {
        self.stop_flag.store(true, .release);
        self.net.deinit(self.io);
    }

    pub fn serve(self: *Server) void {
        while (!self.stop_flag.load(.acquire)) {
            const stream = self.net.accept(self.io) catch return;
            self.handleStream(stream) catch |err| {
                log.warn("webhook connection failed: {s}", .{@errorName(err)});
            };
        }
    }

    fn handleStream(self: *Server, stream: std.Io.net.Stream) !void {
        defer stream.close(self.io);
        var recv_buf: [8192]u8 = undefined;
        var send_buf: [8192]u8 = undefined;
        var reader = stream.reader(self.io, &recv_buf);
        var writer = stream.writer(self.io, &send_buf);
        var http_server = std.http.Server.init(&reader.interface, &writer.interface);

        while (true) {
            var request = http_server.receiveHead() catch return;
            if (request.head.method != .POST) {
                try request.respond("method not allowed", .{ .status = .method_not_allowed, .keep_alive = false });
                return;
            }

            var signature_hex: ?[]const u8 = null;
            var timestamp: ?[]const u8 = null;
            var app_id: ?[]const u8 = null;
            var headers = request.iterateHeaders();
            var owned_headers: [3][]u8 = undefined;
            var owned_count: usize = 0;
            defer for (owned_headers[0..owned_count]) |item| self.allocator.free(item);

            while (headers.next()) |header| {
                if (std.ascii.eqlIgnoreCase(header.name, "X-Signature-Ed25519")) {
                    owned_headers[owned_count] = try self.allocator.dupe(u8, header.value);
                    signature_hex = owned_headers[owned_count];
                    owned_count += 1;
                } else if (std.ascii.eqlIgnoreCase(header.name, "X-Signature-Timestamp")) {
                    owned_headers[owned_count] = try self.allocator.dupe(u8, header.value);
                    timestamp = owned_headers[owned_count];
                    owned_count += 1;
                } else if (std.ascii.eqlIgnoreCase(header.name, "X-Bot-Appid")) {
                    owned_headers[owned_count] = try self.allocator.dupe(u8, header.value);
                    app_id = owned_headers[owned_count];
                    owned_count += 1;
                }
            }

            var body_buf: [4096]u8 = undefined;
            const body_reader = try request.readerExpectContinue(&body_buf);
            const body = body_reader.allocRemaining(self.allocator, .limited(max_body_bytes)) catch {
                try request.respond("payload too large", .{ .status = .payload_too_large, .keep_alive = false });
                return;
            };
            defer self.allocator.free(body);

            var response = handle(self.allocator, self.io, self.config, .{
                .signature_hex = signature_hex,
                .timestamp = timestamp,
                .app_id = app_id,
                .body = body,
            }) catch |err| blk: {
                log.warn("webhook handler error: {s}", .{@errorName(err)});
                break :blk try jsonResponse(self.allocator, .unauthorized, "{\"error\":\"invalid_signature\"}");
            };
            defer response.deinit(self.allocator);

            try request.respond(response.body, .{
                .status = response.status,
                .keep_alive = request.head.keep_alive,
                .extra_headers = &.{.{ .name = "content-type", .value = "application/json" }},
            });
            if (!request.head.keep_alive) return;
        }
    }
};

test "validation callback returns official signature" {
    const body = "{\"d\":{\"plain_token\":\"Arq0D5A61EgUu4OxUvOp\",\"event_ts\":\"1725442341\"},\"op\":13}";
    var response = try handle(std.testing.allocator, std.testing.io, .{
        .secret = "DG5g3B4j9X2KOErG",
        .max_skew_seconds = 0,
    }, .{ .body = body });
    defer response.deinit(std.testing.allocator);
    try std.testing.expectEqual(std.http.Status.ok, response.status);
    try std.testing.expect(std.mem.indexOf(u8, response.body, "Arq0D5A61EgUu4OxUvOp") != null);
    try std.testing.expect(std.mem.indexOf(u8, response.body, "87befc99c42c651b3aac0278e71ada338433ae26fcb24307bdc5ad38c1adc2d01bcfcadc0842edac85e85205028a1132afe09280305f13aa6909ffc2d652c706") != null);
}

test "dispatch requires a valid signature and acks" {
    const secret = "DG5g3B4j9X2KOErG";
    const body = "{\"id\":\"evt\",\"op\":0,\"t\":\"C2C_MESSAGE_CREATE\",\"d\":{\"id\":\"m1\",\"content\":\"hello\",\"author\":{\"user_openid\":\"U\"}}}";
    const ts = "1725442341";
    var hex: [sign.signature_hex_length]u8 = undefined;
    try sign.signHex(secret, ts, body, &hex);

    var seen: bool = false;
    const Ctx = struct {
        fn onEvent(ctx: ?*anyopaque, parsed: *event.ParsedEvent) bool {
            const flag: *bool = @ptrCast(@alignCast(ctx.?));
            flag.* = parsed.event == .c2c_message_create;
            return true;
        }
    };

    var response = try handle(std.testing.allocator, std.testing.io, .{
        .secret = secret,
        .max_skew_seconds = 0,
        .handler = Ctx.onEvent,
        .handler_ctx = &seen,
    }, .{
        .signature_hex = &hex,
        .timestamp = ts,
        .body = body,
    });
    defer response.deinit(std.testing.allocator);
    try std.testing.expect(seen);
    try std.testing.expectEqualStrings("{\"op\":12,\"d\":0}", response.body);
}

test "dispatch rejects missing or bad signatures" {
    const body = "{\"op\":0,\"t\":\"C2C_MESSAGE_CREATE\",\"d\":{\"id\":\"m1\",\"content\":\"hello\"}}";
    var missing = try handle(std.testing.allocator, std.testing.io, .{
        .secret = "DG5g3B4j9X2KOErG",
        .max_skew_seconds = 0,
    }, .{ .body = body });
    defer missing.deinit(std.testing.allocator);
    try std.testing.expectEqual(std.http.Status.unauthorized, missing.status);

    try std.testing.expectError(error.SignatureRejected, handle(std.testing.allocator, std.testing.io, .{
        .secret = "DG5g3B4j9X2KOErG",
        .max_skew_seconds = 0,
    }, .{
        .signature_hex = &@as([128]u8, @splat('0')),
        .timestamp = "1725442341",
        .body = body,
    }));
}

test "http server accepts a signed dispatch" {
    const io = std.testing.io;
    const secret = "DG5g3B4j9X2KOErG";
    var server = try Server.listen(std.testing.allocator, io, .{
        .secret = secret,
        .max_skew_seconds = 0,
    }, "127.0.0.1", 0);
    const bound = server.port();
    const thread = try std.Thread.spawn(.{}, Server.serve, .{&server});
    defer {
        server.stop();
        if (std.Io.net.IpAddress.parseIp4("127.0.0.1", bound)) |addr| {
            if (addr.connect(io, .{ .mode = .stream })) |stream| stream.close(io) else |_| {}
        } else |_| {}
        thread.join();
    }

    const body = "{\"id\":\"evt\",\"op\":0,\"t\":\"C2C_MESSAGE_CREATE\",\"d\":{\"id\":\"m1\",\"content\":\"hello\",\"author\":{\"user_openid\":\"U\"}}}";
    const ts_now = std.Io.Timestamp.now(io, .real).toSeconds();
    var ts_buf: [32]u8 = undefined;
    const ts = try std.fmt.bufPrint(&ts_buf, "{d}", .{ts_now});
    var hex: [sign.signature_hex_length]u8 = undefined;
    try sign.signHex(secret, ts, body, &hex);

    var http: std.http.Client = .{ .allocator = std.testing.allocator, .io = io };
    defer http.deinit();
    var url_buf: [64]u8 = undefined;
    const url = try std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}/", .{bound});
    var response_writer: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer response_writer.deinit();
    const result = try http.fetch(.{
        .location = .{ .url = url },
        .method = .POST,
        .payload = body,
        .response_writer = &response_writer.writer,
        .extra_headers = &.{
            .{ .name = "X-Signature-Ed25519", .value = &hex },
            .{ .name = "X-Signature-Timestamp", .value = ts },
            .{ .name = "content-type", .value = "application/json" },
        },
        .keep_alive = false,
    });
    try std.testing.expectEqual(std.http.Status.ok, result.status);
    try std.testing.expectEqualStrings("{\"op\":12,\"d\":0}", response_writer.written());
}
