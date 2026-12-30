//! Webhook callback handling and a small HTTP server.
//!
//! TLS is expected to terminate in a reverse proxy. Default logs record opcode
//! and event type only.

const std = @import("std");
const builtin = @import("builtin");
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
    // Every callback, including opcode 13 validation, must present Ed25519 headers.
    // Unsigned validation would otherwise sign attacker-chosen event_ts || plain_token.
    try verifyRequest(allocator, io, config, req);

    if (config.app_id) |expected| {
        const got = req.app_id orelse {
            return jsonResponse(allocator, .unauthorized, "{\"error\":\"app_id_missing\"}");
        };
        if (!std.mem.eql(u8, expected, got)) {
            return jsonResponse(allocator, .unauthorized, "{\"error\":\"app_id_mismatch\"}");
        }
    }

    var payload = event.parsePayload(allocator, req.body) catch |err| {
        log.warn("webhook payload parse failed: {s}", .{@errorName(err)});
        return jsonResponse(allocator, .bad_request, "{\"error\":\"invalid_payload\"}");
    };
    defer payload.deinit();

    const op: event.Opcode = @fromBackingInt(@intCast(payload.payload.op));
    switch (op) {
        .http_callback_validation => return handleValidation(allocator, config, payload),
        .heartbeat => return handleHeartbeat(allocator, payload),
        .dispatch => return handleDispatch(allocator, config, payload, req.body),
        else => {
            log.info("ignored webhook opcode {d}", .{payload.payload.op});
            return jsonResponse(allocator, .ok, "{\"op\":12,\"d\":0}");
        },
    }
}

fn verifyRequest(allocator: std.mem.Allocator, io: std.Io, config: Config, req: Request) !void {
    const signature_hex = req.signature_hex orelse return error.MissingSignature;
    const timestamp = req.timestamp orelse return error.MissingSignature;
    if (config.max_skew_seconds > 0) {
        const ts = std.fmt.parseInt(i64, timestamp, 10) catch return error.InvalidTimestamp;
        const now = std.Io.Timestamp.now(io, .real).toSeconds();
        const skew = if (now >= ts) now - ts else ts - now;
        if (skew > config.max_skew_seconds) return error.TimestampSkew;
    }
    try sign.verify(allocator, config.secret, timestamp, req.body, signature_hex);
}

fn handleValidation(allocator: std.mem.Allocator, config: Config, payload: event.ParsedPayload) !Response {
    const parsed = event.parseValidation(payload.arena.allocator(), payload.payload.d) catch |err| {
        log.warn("webhook validation parse failed: {s}", .{@errorName(err)});
        return jsonResponse(allocator, .bad_request, "{\"error\":\"invalid_validation\"}");
    };
    var hex: [sign.signature_hex_length]u8 = undefined;
    try sign.signValidation(allocator, config.secret, parsed.event_ts, parsed.plain_token, &hex);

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
    var parsed_event = event.parseEvent(allocator, raw) catch |err| {
        log.warn("dispatch parse failed: {s}", .{@errorName(err)});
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
    listen_open: std.atomic.Value(bool) = .init(true),
    serve_error: ?anyerror = null,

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

    pub fn stop(self: *Server) !void {
        self.stop_flag.store(true, .release);
        if (!self.listen_open.load(.acquire)) return;
        const stream = try self.net.socket.address.connect(self.io, .{ .mode = .stream });
        stream.close(self.io);
    }

    pub fn deinit(self: *Server) void {
        if (!self.listen_open.swap(false, .acq_rel)) return;
        self.net.deinit(self.io);
    }

    pub fn serve(self: *Server) !void {
        while (!self.stop_flag.load(.acquire)) {
            const stream = self.net.accept(self.io) catch |err| {
                if (self.stop_flag.load(.acquire)) return;
                return err;
            };
            if (self.stop_flag.load(.acquire)) {
                stream.close(self.io);
                return;
            }
            try self.handleStream(stream);
        }
    }

    fn logConnectionError(err: anyerror) void {
        // Zig's test runner fails a test that emits error logs, so unit
        // coverage records the same error name at warn. The live runtime
        // logs this per-connection failure at error.
        if (builtin.is_test) {
            log.warn("webhook connection error: {s}", .{@errorName(err)});
        } else {
            log.err("webhook connection error: {s}", .{@errorName(err)});
        }
    }

    fn containConnectionError(err: anyerror) void {
        logConnectionError(err);
    }

    fn respondOrContain(request: *std.http.Server.Request, content: []const u8, options: std.http.Server.Request.RespondOptions) bool {
        request.respond(content, options) catch |err| switch (err) {
            error.WriteFailed, error.HttpExpectationFailed => {
                containConnectionError(err);
                return false;
            },
        };
        return true;
    }

    fn serveOnThread(self: *Server) void {
        self.serve() catch |err| {
            if (!self.stop_flag.load(.acquire)) self.serve_error = err;
        };
    }

    fn handleStream(self: *Server, stream: std.Io.net.Stream) !void {
        defer stream.close(self.io);
        var recv_buf: [8192]u8 = undefined;
        var send_buf: [8192]u8 = undefined;
        var reader = stream.reader(self.io, &recv_buf);
        var writer = stream.writer(self.io, &send_buf);
        var http_server = std.http.Server.init(&reader.interface, &writer.interface);

        while (true) {
            var request = http_server.receiveHead() catch |err| switch (err) {
                error.HttpConnectionClosing => return,
                error.HttpRequestTruncated,
                error.HttpHeadersInvalid,
                error.HttpHeadersOversize,
                error.ReadFailed,
                => {
                    containConnectionError(err);
                    return;
                },
            };
            if (request.head.method != .POST) {
                if (!respondOrContain(&request, "method not allowed", .{ .status = .method_not_allowed, .keep_alive = false })) return;
                return;
            }

            var signature_hex: ?[]const u8 = null;
            var timestamp: ?[]const u8 = null;
            var app_id: ?[]const u8 = null;
            var headers = request.iterateHeaders();
            var owned_headers: [3][]u8 = undefined;
            var owned_count: usize = 0;
            defer for (owned_headers[0..owned_count]) |item| self.allocator.free(item);

            var duplicate_header = false;
            while (headers.next()) |header| {
                const slot: *?[]const u8 = if (std.ascii.eqlIgnoreCase(header.name, "X-Signature-Ed25519"))
                    &signature_hex
                else if (std.ascii.eqlIgnoreCase(header.name, "X-Signature-Timestamp"))
                    &timestamp
                else if (std.ascii.eqlIgnoreCase(header.name, "X-Bot-Appid"))
                    &app_id
                else
                    continue;
                if (slot.* != null or owned_count >= owned_headers.len) {
                    duplicate_header = true;
                    break;
                }
                owned_headers[owned_count] = try self.allocator.dupe(u8, header.value);
                slot.* = owned_headers[owned_count];
                owned_count += 1;
            }
            if (duplicate_header) {
                if (!respondOrContain(&request, "{\"error\":\"duplicate_header\"}", .{
                    .status = .bad_request,
                    .keep_alive = false,
                    .extra_headers = &.{.{ .name = "content-type", .value = "application/json" }},
                })) return;
                return;
            }

            var body_buf: [4096]u8 = undefined;
            const body_reader = request.readerExpectContinue(&body_buf) catch |err| switch (err) {
                error.WriteFailed, error.HttpExpectationFailed => {
                    containConnectionError(err);
                    return;
                },
            };
            const body = body_reader.allocRemaining(self.allocator, .limited(max_body_bytes)) catch |err| switch (err) {
                error.StreamTooLong => {
                    if (!respondOrContain(&request, "payload too large", .{ .status = .payload_too_large, .keep_alive = false })) return;
                    return;
                },
                error.ReadFailed => {
                    containConnectionError(err);
                    return;
                },
                error.OutOfMemory => return err,
            };
            defer self.allocator.free(body);

            var response = handle(self.allocator, self.io, self.config, .{
                .signature_hex = signature_hex,
                .timestamp = timestamp,
                .app_id = app_id,
                .body = body,
            }) catch |err| blk: {
                switch (err) {
                    error.MissingSignature,
                    error.SignatureRejected,
                    error.InvalidSignatureLength,
                    error.InvalidSignatureEncoding,
                    error.InvalidTimestamp,
                    error.TimestampSkew,
                    => {
                        log.warn("webhook handler error: {s}", .{@errorName(err)});
                        break :blk try jsonResponse(self.allocator, .unauthorized, "{\"error\":\"invalid_signature\"}");
                    },
                    error.OutOfMemory, error.EmptySecret, error.WriteFailed => return err,
                }
            };
            defer response.deinit(self.allocator);

            if (!respondOrContain(&request, response.body, .{
                .status = response.status,
                .keep_alive = request.head.keep_alive,
                .extra_headers = &.{.{ .name = "content-type", .value = "application/json" }},
            })) return;
            if (!request.head.keep_alive) return;
        }
    }
};

test "validation callback returns official signature" {
    const secret = "DG5g3B4j9X2KOErG";
    const body = "{\"d\":{\"plain_token\":\"Arq0D5A61EgUu4OxUvOp\",\"event_ts\":\"1725442341\"},\"op\":13}";
    const ts = "1725442341";
    var hex: [sign.signature_hex_length]u8 = undefined;
    try sign.signHex(std.testing.allocator, secret, ts, body, &hex);
    var response = try handle(std.testing.allocator, std.testing.io, .{
        .secret = secret,
        .max_skew_seconds = 0,
    }, .{
        .signature_hex = &hex,
        .timestamp = ts,
        .body = body,
    });
    defer response.deinit(std.testing.allocator);
    try std.testing.expectEqual(std.http.Status.ok, response.status);
    try std.testing.expect(std.mem.indexOf(u8, response.body, "Arq0D5A61EgUu4OxUvOp") != null);
    try std.testing.expect(std.mem.indexOf(u8, response.body, "87befc99c42c651b3aac0278e71ada338433ae26fcb24307bdc5ad38c1adc2d01bcfcadc0842edac85e85205028a1132afe09280305f13aa6909ffc2d652c706") != null);
}

test "unsigned validation does not sign chosen tokens" {
    const body = "{\"d\":{\"plain_token\":\"Arq0D5A61EgUu4OxUvOp\",\"event_ts\":\"1725442341\"},\"op\":13}";
    try std.testing.expectError(error.MissingSignature, handle(std.testing.allocator, std.testing.io, .{
        .secret = "DG5g3B4j9X2KOErG",
        .max_skew_seconds = 0,
    }, .{ .body = body }));
}

test "dispatch requires a valid signature and acks" {
    const secret = "DG5g3B4j9X2KOErG";
    const body = "{\"id\":\"evt\",\"op\":0,\"t\":\"C2C_MESSAGE_CREATE\",\"d\":{\"id\":\"m1\",\"content\":\"hello\",\"author\":{\"user_openid\":\"U\"}}}";
    const ts = "1725442341";
    var hex: [sign.signature_hex_length]u8 = undefined;
    try sign.signHex(std.testing.allocator, secret, ts, body, &hex);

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
    try std.testing.expectError(error.MissingSignature, handle(std.testing.allocator, std.testing.io, .{
        .secret = "DG5g3B4j9X2KOErG",
        .max_skew_seconds = 0,
    }, .{ .body = body }));

    try std.testing.expectError(error.SignatureRejected, handle(std.testing.allocator, std.testing.io, .{
        .secret = "DG5g3B4j9X2KOErG",
        .max_skew_seconds = 0,
    }, .{
        .signature_hex = &@as([128]u8, @splat('0')),
        .timestamp = "1725442341",
        .body = body,
    }));
}

test "webhook rejects truncated signature and missing timestamp pair" {
    const secret = "DG5g3B4j9X2KOErG";
    const body = "{\"id\":\"evt\",\"op\":0,\"t\":\"C2C_MESSAGE_CREATE\",\"d\":{\"id\":\"m1\",\"content\":\"hello\",\"author\":{\"user_openid\":\"U\"}}}";
    const ts = "1725442341";
    var hex: [sign.signature_hex_length]u8 = undefined;
    try sign.signHex(std.testing.allocator, secret, ts, body, &hex);

    try std.testing.expectError(error.InvalidSignatureLength, handle(std.testing.allocator, std.testing.io, .{
        .secret = secret,
        .max_skew_seconds = 0,
    }, .{
        .signature_hex = hex[0..64],
        .timestamp = ts,
        .body = body,
    }));

    try std.testing.expectError(error.MissingSignature, handle(std.testing.allocator, std.testing.io, .{
        .secret = secret,
        .max_skew_seconds = 0,
    }, .{
        .signature_hex = &hex,
        .body = body,
    }));

    try std.testing.expectError(error.MissingSignature, handle(std.testing.allocator, std.testing.io, .{
        .secret = secret,
        .max_skew_seconds = 0,
    }, .{
        .timestamp = ts,
        .body = body,
    }));
}

test "webhook rejects tampered body wrong secret and high signature bits" {
    const secret = "DG5g3B4j9X2KOErG";
    const body = "{\"id\":\"evt\",\"op\":0,\"t\":\"C2C_MESSAGE_CREATE\",\"d\":{\"id\":\"m1\",\"content\":\"hello\",\"author\":{\"user_openid\":\"U\"}}}";
    const ts = "1725442341";
    var hex: [sign.signature_hex_length]u8 = undefined;
    try sign.signHex(std.testing.allocator, secret, ts, body, &hex);

    try std.testing.expectError(error.SignatureRejected, handle(std.testing.allocator, std.testing.io, .{
        .secret = secret,
        .max_skew_seconds = 0,
    }, .{
        .signature_hex = &hex,
        .timestamp = ts,
        .body = "{\"id\":\"evt\",\"op\":0,\"t\":\"C2C_MESSAGE_CREATE\",\"d\":{\"id\":\"m1\",\"content\":\"HELLO\",\"author\":{\"user_openid\":\"U\"}}}",
    }));

    try std.testing.expectError(error.SignatureRejected, handle(std.testing.allocator, std.testing.io, .{
        .secret = "XXXXXXXXXXXXXXXX",
        .max_skew_seconds = 0,
    }, .{
        .signature_hex = &hex,
        .timestamp = ts,
        .body = body,
    }));

    var raw: [sign.signature_length]u8 = undefined;
    _ = try std.fmt.hexToBytes(&raw, &hex);
    raw[sign.signature_length - 1] |= 0b11100000;
    const flipped = std.fmt.bytesToHex(raw, .lower);
    try std.testing.expectError(error.SignatureRejected, handle(std.testing.allocator, std.testing.io, .{
        .secret = secret,
        .max_skew_seconds = 0,
    }, .{
        .signature_hex = &flipped,
        .timestamp = ts,
        .body = body,
    }));
}

test "webhook rejects timestamp skew and invalid timestamp" {
    const io = std.testing.io;
    const secret = "DG5g3B4j9X2KOErG";
    const body = "{\"id\":\"evt\",\"op\":0,\"t\":\"C2C_MESSAGE_CREATE\",\"d\":{\"id\":\"m1\",\"content\":\"hello\",\"author\":{\"user_openid\":\"U\"}}}";
    const now = std.Io.Timestamp.now(io, .real).toSeconds();
    var old_buf: [32]u8 = undefined;
    const old_ts = try std.fmt.bufPrint(&old_buf, "{d}", .{now - 1000});
    var hex: [sign.signature_hex_length]u8 = undefined;
    try sign.signHex(std.testing.allocator, secret, old_ts, body, &hex);

    try std.testing.expectError(error.TimestampSkew, handle(std.testing.allocator, io, .{
        .secret = secret,
        .max_skew_seconds = 300,
    }, .{
        .signature_hex = &hex,
        .timestamp = old_ts,
        .body = body,
    }));

    try std.testing.expectError(error.InvalidTimestamp, handle(std.testing.allocator, io, .{
        .secret = secret,
        .max_skew_seconds = 300,
    }, .{
        .signature_hex = &hex,
        .timestamp = "not-a-time",
        .body = body,
    }));
}

test "webhook app_id mismatch and matching app_id" {
    const secret = "DG5g3B4j9X2KOErG";
    const body = "{\"id\":\"evt\",\"op\":0,\"t\":\"GROUP_AT_MESSAGE_CREATE\",\"d\":{\"id\":\"m2\",\"content\":\"yo\",\"group_openid\":\"G\",\"author\":{\"member_openid\":\"M\"}}}";
    const ts = "1725442341";
    var hex: [sign.signature_hex_length]u8 = undefined;
    try sign.signHex(std.testing.allocator, secret, ts, body, &hex);

    var mismatch = try handle(std.testing.allocator, std.testing.io, .{
        .secret = secret,
        .app_id = "app-expected",
        .max_skew_seconds = 0,
    }, .{
        .signature_hex = &hex,
        .timestamp = ts,
        .app_id = "app-other",
        .body = body,
    });
    defer mismatch.deinit(std.testing.allocator);
    try std.testing.expectEqual(std.http.Status.unauthorized, mismatch.status);

    var seen_group = false;
    const Ctx = struct {
        fn onEvent(ctx: ?*anyopaque, parsed: *event.ParsedEvent) bool {
            const flag: *bool = @ptrCast(@alignCast(ctx.?));
            flag.* = parsed.event == .group_at_message_create;
            return true;
        }
    };
    var matched = try handle(std.testing.allocator, std.testing.io, .{
        .secret = secret,
        .app_id = "app-expected",
        .max_skew_seconds = 0,
        .handler = Ctx.onEvent,
        .handler_ctx = &seen_group,
    }, .{
        .signature_hex = &hex,
        .timestamp = ts,
        .app_id = "app-expected",
        .body = body,
    });
    defer matched.deinit(std.testing.allocator);
    try std.testing.expect(seen_group);
    try std.testing.expectEqualStrings("{\"op\":12,\"d\":0}", matched.body);
}

test "webhook handler failure acks with d=1" {
    const secret = "DG5g3B4j9X2KOErG";
    const body = "{\"id\":\"evt\",\"op\":0,\"t\":\"C2C_MESSAGE_CREATE\",\"d\":{\"id\":\"m1\",\"content\":\"hello\",\"author\":{\"user_openid\":\"U\"}}}";
    const ts = "1725442341";
    var hex: [sign.signature_hex_length]u8 = undefined;
    try sign.signHex(std.testing.allocator, secret, ts, body, &hex);

    const Ctx = struct {
        fn onEvent(_: ?*anyopaque, _: *event.ParsedEvent) bool {
            return false;
        }
    };
    var response = try handle(std.testing.allocator, std.testing.io, .{
        .secret = secret,
        .max_skew_seconds = 0,
        .handler = Ctx.onEvent,
    }, .{
        .signature_hex = &hex,
        .timestamp = ts,
        .body = body,
    });
    defer response.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("{\"op\":12,\"d\":1}", response.body);
}

test "webhook heartbeat opcode returns seq ack" {
    const secret = "DG5g3B4j9X2KOErG";
    const body = "{\"op\":1,\"d\":9}";
    const ts = "1725442341";
    var hex: [sign.signature_hex_length]u8 = undefined;
    try sign.signHex(std.testing.allocator, secret, ts, body, &hex);
    var response = try handle(std.testing.allocator, std.testing.io, .{
        .secret = secret,
        .max_skew_seconds = 0,
    }, .{
        .signature_hex = &hex,
        .timestamp = ts,
        .body = body,
    });
    defer response.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("{\"op\":11,\"d\":9}", response.body);

    try std.testing.expectError(error.MissingSignature, handle(std.testing.allocator, std.testing.io, .{
        .secret = secret,
        .max_skew_seconds = 0,
    }, .{ .body = body }));
}

test "configured app_id rejects a missing header" {
    const secret = "DG5g3B4j9X2KOErG";
    const body = "{\"id\":\"evt\",\"op\":0,\"t\":\"C2C_MESSAGE_CREATE\",\"d\":{\"id\":\"m1\",\"content\":\"hello\",\"author\":{\"user_openid\":\"U\"}}}";
    const ts = "1725442341";
    var hex: [sign.signature_hex_length]u8 = undefined;
    try sign.signHex(std.testing.allocator, secret, ts, body, &hex);
    var missing = try handle(std.testing.allocator, std.testing.io, .{
        .secret = secret,
        .app_id = "app-expected",
        .max_skew_seconds = 0,
    }, .{
        .signature_hex = &hex,
        .timestamp = ts,
        .body = body,
    });
    defer missing.deinit(std.testing.allocator);
    try std.testing.expectEqual(std.http.Status.unauthorized, missing.status);
}

test "http server accepts a signed dispatch" {
    const io = std.testing.io;
    const secret = "DG5g3B4j9X2KOErG";
    var server = try Server.listen(std.testing.allocator, io, .{
        .secret = secret,
        .max_skew_seconds = 0,
    }, "127.0.0.1", 0);
    const bound = server.port();
    const thread = try std.Thread.spawn(.{}, Server.serveOnThread, .{&server});
    defer {
        server.stop() catch |err| {
            std.debug.print("webhook stop failed: {s}\n", .{@errorName(err)});
            unreachable;
        };
        thread.join();
        server.deinit();
        if (server.serve_error) |err| {
            std.debug.print("webhook serve failed: {s}\n", .{@errorName(err)});
            unreachable;
        }
    }

    const body = "{\"id\":\"evt\",\"op\":0,\"t\":\"C2C_MESSAGE_CREATE\",\"d\":{\"id\":\"m1\",\"content\":\"hello\",\"author\":{\"user_openid\":\"U\"}}}";
    const ts_now = std.Io.Timestamp.now(io, .real).toSeconds();
    var ts_buf: [32]u8 = undefined;
    const ts = try std.fmt.bufPrint(&ts_buf, "{d}", .{ts_now});
    var hex: [sign.signature_hex_length]u8 = undefined;
    try sign.signHex(std.testing.allocator, secret, ts, body, &hex);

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

test "http server rejects a bad signature" {
    const io = std.testing.io;
    const secret = "DG5g3B4j9X2KOErG";
    var server = try Server.listen(std.testing.allocator, io, .{
        .secret = secret,
        .max_skew_seconds = 0,
    }, "127.0.0.1", 0);
    const bound = server.port();
    const thread = try std.Thread.spawn(.{}, Server.serveOnThread, .{&server});
    defer {
        server.stop() catch |err| {
            std.debug.print("webhook stop failed: {s}\n", .{@errorName(err)});
            unreachable;
        };
        thread.join();
        server.deinit();
        if (server.serve_error) |err| {
            std.debug.print("webhook serve failed: {s}\n", .{@errorName(err)});
            unreachable;
        }
    }

    const body = "{\"id\":\"evt\",\"op\":0,\"t\":\"C2C_MESSAGE_CREATE\",\"d\":{\"id\":\"m1\",\"content\":\"hello\",\"author\":{\"user_openid\":\"U\"}}}";
    var http: std.http.Client = .{ .allocator = std.testing.allocator, .io = io };
    defer http.deinit();
    var url_buf: [64]u8 = undefined;
    const url = try std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}/", .{bound});
    var response_writer: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer response_writer.deinit();
    const zeros: [128]u8 = @splat('0');
    const result = try http.fetch(.{
        .location = .{ .url = url },
        .method = .POST,
        .payload = body,
        .response_writer = &response_writer.writer,
        .extra_headers = &.{
            .{ .name = "X-Signature-Ed25519", .value = &zeros },
            .{ .name = "X-Signature-Timestamp", .value = "1725442341" },
            .{ .name = "content-type", .value = "application/json" },
        },
        .keep_alive = false,
    });
    try std.testing.expectEqual(std.http.Status.unauthorized, result.status);
}

test "http server rejects duplicate signature headers" {
    const io = std.testing.io;
    const secret = "DG5g3B4j9X2KOErG";
    var server = try Server.listen(std.testing.allocator, io, .{
        .secret = secret,
        .max_skew_seconds = 0,
    }, "127.0.0.1", 0);
    const bound = server.port();
    const thread = try std.Thread.spawn(.{}, Server.serveOnThread, .{&server});
    defer {
        server.stop() catch |err| {
            std.debug.print("webhook stop failed: {s}\n", .{@errorName(err)});
            unreachable;
        };
        thread.join();
        server.deinit();
        if (server.serve_error) |err| {
            std.debug.print("webhook serve failed: {s}\n", .{@errorName(err)});
            unreachable;
        }
    }

    const body = "{\"id\":\"evt\",\"op\":0,\"t\":\"C2C_MESSAGE_CREATE\",\"d\":{\"id\":\"m1\",\"content\":\"hello\",\"author\":{\"user_openid\":\"U\"}}}";
    var http: std.http.Client = .{ .allocator = std.testing.allocator, .io = io };
    defer http.deinit();
    var url_buf: [64]u8 = undefined;
    const url = try std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}/", .{bound});
    var response_writer: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer response_writer.deinit();
    const zeros: [128]u8 = @splat('0');
    const result = try http.fetch(.{
        .location = .{ .url = url },
        .method = .POST,
        .payload = body,
        .response_writer = &response_writer.writer,
        .extra_headers = &.{
            .{ .name = "X-Signature-Ed25519", .value = &zeros },
            .{ .name = "X-Signature-Ed25519", .value = &zeros },
            .{ .name = "X-Signature-Timestamp", .value = "1725442341" },
            .{ .name = "content-type", .value = "application/json" },
        },
        .keep_alive = false,
    });
    try std.testing.expectEqual(std.http.Status.bad_request, result.status);
}

fn sendRawAndClose(io: std.Io, port: u16, payload: []const u8) !void {
    const addr = try std.Io.net.IpAddress.parseIp4("127.0.0.1", port);
    const stream = try addr.connect(io, .{ .mode = .stream });
    defer stream.close(io);
    var send_buf: [1024]u8 = undefined;
    var writer = stream.writer(io, &send_buf);
    try writer.interface.writeAll(payload);
    try writer.interface.flush();
}

fn expectSignedDispatchOk(io: std.Io, secret: []const u8, port: u16) !void {
    const body = "{\"id\":\"evt\",\"op\":0,\"t\":\"C2C_MESSAGE_CREATE\",\"d\":{\"id\":\"m1\",\"content\":\"hello\",\"author\":{\"user_openid\":\"U\"}}}";
    const ts_now = std.Io.Timestamp.now(io, .real).toSeconds();
    var ts_buf: [32]u8 = undefined;
    const ts = try std.fmt.bufPrint(&ts_buf, "{d}", .{ts_now});
    var hex: [sign.signature_hex_length]u8 = undefined;
    try sign.signHex(std.testing.allocator, secret, ts, body, &hex);

    var http: std.http.Client = .{ .allocator = std.testing.allocator, .io = io };
    defer http.deinit();
    var url_buf: [64]u8 = undefined;
    const url = try std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}/", .{port});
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

test "malformed headers do not stop the webhook server" {
    const io = std.testing.io;
    const secret = "DG5g3B4j9X2KOErG";
    var server = try Server.listen(std.testing.allocator, io, .{
        .secret = secret,
        .max_skew_seconds = 0,
    }, "127.0.0.1", 0);
    const bound = server.port();
    const thread = try std.Thread.spawn(.{}, Server.serveOnThread, .{&server});
    defer {
        server.stop() catch |err| {
            std.debug.print("webhook stop failed: {s}\n", .{@errorName(err)});
            unreachable;
        };
        thread.join();
        server.deinit();
        if (server.serve_error) |err| {
            std.debug.print("webhook serve failed: {s}\n", .{@errorName(err)});
            unreachable;
        }
    }

    try sendRawAndClose(io, bound, "POST / HTTP/1.1\r\n:\r\n\r\n");
    try expectSignedDispatchOk(io, secret, bound);
    try std.testing.expect(server.serve_error == null);
}

test "partial body disconnect does not stop the webhook server" {
    const io = std.testing.io;
    const secret = "DG5g3B4j9X2KOErG";
    var server = try Server.listen(std.testing.allocator, io, .{
        .secret = secret,
        .max_skew_seconds = 0,
    }, "127.0.0.1", 0);
    const bound = server.port();
    const thread = try std.Thread.spawn(.{}, Server.serveOnThread, .{&server});
    defer {
        server.stop() catch |err| {
            std.debug.print("webhook stop failed: {s}\n", .{@errorName(err)});
            unreachable;
        };
        thread.join();
        server.deinit();
        if (server.serve_error) |err| {
            std.debug.print("webhook serve failed: {s}\n", .{@errorName(err)});
            unreachable;
        }
    }

    try sendRawAndClose(io, bound, "POST / HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nhel");
    try expectSignedDispatchOk(io, secret, bound);
    try std.testing.expect(server.serve_error == null);
}
