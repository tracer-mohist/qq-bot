//! Structured operational logs for the live runtime.
//!
//! Every operational line is one JSON object. Message bodies are omitted
//! unless `log_message_bodies` is true. Known secrets are replaced with
//! `[redacted]` before a line is written.

const std = @import("std");
const Io = std.Io;
const ports = @import("../ports.zig");

pub const redacted_label = "[redacted]";
const min_secret_len = 8;
const max_secrets = 4;

const Bound = struct {
    io: Io,
    secrets: [max_secrets][]const u8 = .{ "", "", "", "" },
    secret_count: usize = 0,
};

var bound: Bound = .{ .io = undefined };
var bound_ready = false;
var mutex: Io.Mutex = .init;
var capture_allocator: ?std.mem.Allocator = null;
var capture_buf: std.ArrayList(u8) = .empty;

pub fn bind(io: Io, secrets: []const []const u8) void {
    bound = .{
        .io = io,
    };
    for (secrets) |secret| {
        if (secret.len < min_secret_len) continue;
        if (bound.secret_count >= max_secrets) break;
        bound.secrets[bound.secret_count] = secret;
        bound.secret_count += 1;
    }
    bound_ready = true;
}

pub fn unbind() void {
    bound_ready = false;
    bound.secret_count = 0;
}

pub fn logFn(
    comptime level: std.log.Level,
    comptime scope: @EnumLiteral(),
    comptime format: []const u8,
    args: anytype,
) void {
    var msg_buf: [1024]u8 = undefined;
    const msg = std.fmt.bufPrint(&msg_buf, format, args) catch format;
    emitStd(level, @tagName(scope), msg) catch {};
}

pub fn logStd(level: std.log.Level, scope: []const u8, msg: []const u8) !void {
    try emitStd(level, scope, msg);
}

pub fn logError(event: []const u8, err: anyerror) !void {
    try emitApp(.err, event, err);
}

pub fn logInbound(message: ports.InboundMessage, log_message_bodies: bool) !void {
    try emitInbound(message, log_message_bodies);
}

pub fn startCapture(allocator: std.mem.Allocator) void {
    stopCapture();
    capture_allocator = allocator;
    capture_buf = .empty;
}

pub fn stopCapture() void {
    if (capture_allocator) |allocator| {
        capture_buf.deinit(allocator);
    }
    capture_allocator = null;
    capture_buf = .empty;
}

pub fn captured() []const u8 {
    return capture_buf.items;
}

fn levelText(level: std.log.Level) []const u8 {
    return switch (level) {
        .err => "error",
        .warn => "warning",
        .info => "info",
        .debug => "debug",
    };
}

fn emitStd(level: std.log.Level, scope: []const u8, msg: []const u8) !void {
    var allocating: Io.Writer.Allocating = .init(std.heap.page_allocator);
    defer allocating.deinit();
    try std.json.Stringify.value(.{
        .level = levelText(level),
        .scope = scope,
        .msg = msg,
    }, .{}, &allocating.writer);
    try writeLine(allocating.written());
}

fn emitApp(level: std.log.Level, event: []const u8, err: ?anyerror) !void {
    var allocating: Io.Writer.Allocating = .init(std.heap.page_allocator);
    defer allocating.deinit();
    if (err) |value| {
        try std.json.Stringify.value(.{
            .level = levelText(level),
            .scope = "qq_bot",
            .event = event,
            .err = @errorName(value),
        }, .{}, &allocating.writer);
    } else {
        try std.json.Stringify.value(.{
            .level = levelText(level),
            .scope = "qq_bot",
            .event = event,
        }, .{}, &allocating.writer);
    }
    try writeLine(allocating.written());
}

fn emitInbound(message: ports.InboundMessage, include_body: bool) !void {
    var allocating: Io.Writer.Allocating = .init(std.heap.page_allocator);
    defer allocating.deinit();
    if (include_body) {
        try std.json.Stringify.value(.{
            .level = "info",
            .scope = "qq_bot",
            .event = "inbound",
            .kind = @tagName(message.kind),
            .message_id = message.message_id,
            .content = message.content,
        }, .{}, &allocating.writer);
    } else {
        try std.json.Stringify.value(.{
            .level = "info",
            .scope = "qq_bot",
            .event = "inbound",
            .kind = @tagName(message.kind),
            .message_id = message.message_id,
        }, .{}, &allocating.writer);
    }
    try writeLine(allocating.written());
}

fn writeLine(raw: []const u8) !void {
    const io = currentIo();
    mutex.lockUncancelable(io);
    defer mutex.unlock(io);

    const redacted = try redactAlloc(std.heap.page_allocator, raw);
    defer std.heap.page_allocator.free(redacted);

    if (capture_allocator) |allocator| {
        try capture_buf.appendSlice(allocator, redacted);
        try capture_buf.append(allocator, '\n');
        return;
    }

    var buf: [256]u8 = undefined;
    var writer = Io.File.Writer.init(.stderr(), io, &buf);
    try writer.interface.writeAll(redacted);
    try writer.interface.writeAll("\n");
    try writer.interface.flush();
}

fn currentIo() Io {
    if (bound_ready) return bound.io;
    return std.Options.debug_io;
}

fn redactAlloc(allocator: std.mem.Allocator, input: []const u8) ![]u8 {
    var current = try allocator.dupe(u8, input);
    errdefer allocator.free(current);
    if (!bound_ready) return current;
    var index: usize = 0;
    while (index < bound.secret_count) : (index += 1) {
        const secret = bound.secrets[index];
        if (secret.len < min_secret_len) continue;
        while (std.mem.indexOf(u8, current, secret)) |idx| {
            const next_len = current.len - secret.len + redacted_label.len;
            const next = try allocator.alloc(u8, next_len);
            @memcpy(next[0..idx], current[0..idx]);
            @memcpy(next[idx..][0..redacted_label.len], redacted_label);
            @memcpy(next[idx + redacted_label.len ..], current[idx + secret.len ..]);
            allocator.free(current);
            current = next;
        }
    }
    return current;
}

test "structured log line is one JSON object" {
    const io = std.testing.io;
    bind(io, &.{});
    defer unbind();
    startCapture(std.testing.allocator);
    defer stopCapture();

    try logStd(.info, "qq_api_gateway", "dispatch event C2C_MESSAGE_CREATE");
    const line = std.mem.trim(u8, captured(), "\n");
    try std.testing.expect(std.mem.startsWith(u8, line, "{"));
    try std.testing.expect(std.mem.indexOf(u8, line, "\"level\":\"info\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, line, "\"scope\":\"qq_api_gateway\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, line, "\"msg\":\"dispatch event C2C_MESSAGE_CREATE\"") != null);
}

test "inbound logs omit message bodies by default" {
    const io = std.testing.io;
    bind(io, &.{});
    defer unbind();
    startCapture(std.testing.allocator);
    defer stopCapture();

    try logInbound(.{
        .kind = .c2c,
        .message_id = "m-body",
        .content = "unique-body-text-xyz",
        .user_openid = "u1",
    }, false);
    try std.testing.expect(std.mem.indexOf(u8, captured(), "unique-body-text-xyz") == null);
    try std.testing.expect(std.mem.indexOf(u8, captured(), "\"message_id\":\"m-body\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, captured(), "\"content\"") == null);
}

test "inbound logs include message bodies when enabled" {
    const io = std.testing.io;
    bind(io, &.{});
    defer unbind();
    startCapture(std.testing.allocator);
    defer stopCapture();

    try logInbound(.{
        .kind = .group,
        .message_id = "m-body-on",
        .content = "unique-body-text-xyz",
        .group_openid = "g1",
        .member_openid = "mem1",
    }, true);
    try std.testing.expect(std.mem.indexOf(u8, captured(), "\"content\":\"unique-body-text-xyz\"") != null);
}

test "operational logs redact bound secrets" {
    const io = std.testing.io;
    bind(io, &.{ "super-secret-value", "deepseek-secret-key" });
    defer unbind();
    startCapture(std.testing.allocator);
    defer stopCapture();

    try logStd(.warn, "qq_api_token", "auth super-secret-value and deepseek-secret-key");
    try logInbound(.{
        .kind = .c2c,
        .message_id = "m-secret",
        .content = "please use super-secret-value",
        .user_openid = "u1",
    }, true);
    try std.testing.expect(std.mem.indexOf(u8, captured(), "super-secret-value") == null);
    try std.testing.expect(std.mem.indexOf(u8, captured(), "deepseek-secret-key") == null);
    try std.testing.expect(std.mem.indexOf(u8, captured(), redacted_label) != null);
}

test "error events use the same JSON format" {
    const io = std.testing.io;
    bind(io, &.{});
    defer unbind();
    startCapture(std.testing.allocator);
    defer stopCapture();

    try logError("reply failed", error.SendFailed);
    const line = std.mem.trim(u8, captured(), "\n");
    try std.testing.expect(std.mem.indexOf(u8, line, "\"level\":\"error\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, line, "\"event\":\"reply failed\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, line, "\"err\":\"SendFailed\"") != null);
}
