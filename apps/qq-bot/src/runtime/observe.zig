//! Structured operational logs for the live runtime.
//!
//! Every operational line is one JSON object. Message bodies are omitted
//! unless `log_message_bodies` is true. Known secrets are replaced with
//! `[redacted]` before a line is written.

const std = @import("std");
const Io = std.Io;
const ports = @import("../ports.zig");

pub const redacted_label = "[redacted]";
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
var dropped_lines: std.atomic.Value(u64) = .init(0);
var write_fail_for_test: std.atomic.Value(bool) = .init(false);

pub fn bind(io: Io, secrets: []const []const u8) void {
    bound = .{
        .io = io,
    };
    for (secrets) |secret| {
        if (secret.len == 0) continue;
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
    logFnEmit(level, @tagName(scope), format, args) catch {
        _ = dropped_lines.fetchAdd(1, .seq_cst);
    };
}

fn logFnEmit(
    level: std.log.Level,
    scope: []const u8,
    comptime format: []const u8,
    args: anytype,
) !void {
    var allocating: Io.Writer.Allocating = .init(std.heap.page_allocator);
    defer allocating.deinit();
    try allocating.writer.print(format, args);
    try emitStd(level, scope, allocating.written());
}

pub fn logStd(level: std.log.Level, scope: []const u8, msg: []const u8) !void {
    try emitStd(level, scope, msg);
}

pub fn logError(event: []const u8, err: anyerror) !void {
    try emitApp(.err, event, err);
}

pub fn logSendRejection(err_code: ?i64, http_status: u16, dropped: bool) !void {
    const allocator = std.heap.page_allocator;
    var allocating: Io.Writer.Allocating = .init(allocator);
    defer allocating.deinit();
    try std.json.Stringify.value(.{
        .level = "warning",
        .scope = "qq_bot",
        .event = "send rejected",
        .err_code = err_code,
        .http_status = http_status,
        .dropped = dropped,
    }, .{}, &allocating.writer);
    try writeLine(allocating.written());
}

pub fn droppedCount() u64 {
    return dropped_lines.load(.seq_cst);
}

pub fn resetDropped() void {
    dropped_lines.store(0, .seq_cst);
}

pub fn failWrites(fail: bool) void {
    write_fail_for_test.store(fail, .seq_cst);
}

pub fn reportDropped() !void {
    const count = dropped_lines.swap(0, .seq_cst);
    if (count == 0) return;
    errdefer _ = dropped_lines.fetchAdd(count, .seq_cst);

    var buf: [64]u8 = undefined;
    const event = try std.fmt.bufPrint(&buf, "dropped log lines: {d}", .{count});
    try logError(event, error.WriteFailed);
}

pub fn shutdown() !void {
    const report = reportDropped();
    unbind();
    try report;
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
    const allocator = std.heap.page_allocator;
    const redacted_scope = try redactAlloc(allocator, scope);
    defer allocator.free(redacted_scope);
    const redacted_msg = try redactAlloc(allocator, msg);
    defer allocator.free(redacted_msg);

    var allocating: Io.Writer.Allocating = .init(allocator);
    defer allocating.deinit();
    try std.json.Stringify.value(.{
        .level = levelText(level),
        .scope = redacted_scope,
        .msg = redacted_msg,
    }, .{}, &allocating.writer);
    try writeLine(allocating.written());
}

fn emitApp(level: std.log.Level, event: []const u8, err: ?anyerror) !void {
    const allocator = std.heap.page_allocator;
    const redacted_event = try redactAlloc(allocator, event);
    defer allocator.free(redacted_event);

    var allocating: Io.Writer.Allocating = .init(allocator);
    defer allocating.deinit();
    if (err) |value| {
        try std.json.Stringify.value(.{
            .level = levelText(level),
            .scope = "qq_bot",
            .event = redacted_event,
            .err = @errorName(value),
        }, .{}, &allocating.writer);
    } else {
        try std.json.Stringify.value(.{
            .level = levelText(level),
            .scope = "qq_bot",
            .event = redacted_event,
        }, .{}, &allocating.writer);
    }
    try writeLine(allocating.written());
}

fn emitInbound(message: ports.InboundMessage, include_body: bool) !void {
    const allocator = std.heap.page_allocator;
    const redacted_id = try redactAlloc(allocator, message.message_id);
    defer allocator.free(redacted_id);
    const redacted_content = try redactAlloc(allocator, message.content);
    defer allocator.free(redacted_content);

    var allocating: Io.Writer.Allocating = .init(allocator);
    defer allocating.deinit();
    if (include_body) {
        try std.json.Stringify.value(.{
            .level = "info",
            .scope = "qq_bot",
            .event = "inbound",
            .kind = @tagName(message.kind),
            .message_id = redacted_id,
            .content = redacted_content,
        }, .{}, &allocating.writer);
    } else {
        try std.json.Stringify.value(.{
            .level = "info",
            .scope = "qq_bot",
            .event = "inbound",
            .kind = @tagName(message.kind),
            .message_id = redacted_id,
        }, .{}, &allocating.writer);
    }
    try writeLine(allocating.written());
}

fn writeLine(raw: []const u8) !void {
    const io = currentIo();
    mutex.lockUncancelable(io);
    defer mutex.unlock(io);

    if (write_fail_for_test.load(.seq_cst)) return error.WriteFailed;

    const redacted = try redactJsonAlloc(std.heap.page_allocator, raw);
    defer std.heap.page_allocator.free(redacted);

    if (capture_allocator) |allocator| {
        try capture_buf.appendSlice(allocator, redacted);
        try capture_buf.append(allocator, '\n');
        return;
    }

    var buf: [256]u8 = undefined;
    var writer = Io.File.Writer.initStreaming(.stderr(), io, &buf);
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
        current = try replaceAll(allocator, current, bound.secrets[index]);
    }
    return current;
}

fn redactJsonAlloc(allocator: std.mem.Allocator, input: []const u8) ![]u8 {
    var current = try redactAlloc(allocator, input);
    errdefer allocator.free(current);
    if (!bound_ready) return current;
    var index: usize = 0;
    while (index < bound.secret_count) : (index += 1) {
        const escaped = try jsonEscapedAlloc(allocator, bound.secrets[index]);
        defer allocator.free(escaped);
        if (std.mem.eql(u8, escaped, bound.secrets[index])) continue;
        current = try replaceAll(allocator, current, escaped);
    }
    return current;
}

fn jsonEscapedAlloc(allocator: std.mem.Allocator, secret: []const u8) ![]u8 {
    var allocating: Io.Writer.Allocating = .init(allocator);
    defer allocating.deinit();
    try std.json.Stringify.value(secret, .{}, &allocating.writer);
    const quoted = allocating.written();
    if (quoted.len < 2) return allocator.dupe(u8, secret);
    return allocator.dupe(u8, quoted[1 .. quoted.len - 1]);
}

fn replaceAll(allocator: std.mem.Allocator, current_in: []u8, needle: []const u8) ![]u8 {
    var current = current_in;
    if (needle.len == 0) return current;
    var search_from: usize = 0;
    while (std.mem.indexOfPos(u8, current, search_from, needle)) |idx| {
        const next_len = current.len - needle.len + redacted_label.len;
        const next = try allocator.alloc(u8, next_len);
        @memcpy(next[0..idx], current[0..idx]);
        @memcpy(next[idx..][0..redacted_label.len], redacted_label);
        @memcpy(next[idx + redacted_label.len ..], current[idx + needle.len ..]);
        allocator.free(current);
        current = next;
        search_from = idx + redacted_label.len;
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

test "operational logs redact a short bound secret" {
    const io = std.testing.io;
    bind(io, &.{"short7x"});
    defer unbind();
    startCapture(std.testing.allocator);
    defer stopCapture();

    try logStd(.info, "qq_bot", "token short7x here");
    try logInbound(.{
        .kind = .c2c,
        .message_id = "m-short",
        .content = "token short7x here",
        .user_openid = "u1",
    }, true);
    try std.testing.expect(std.mem.indexOf(u8, captured(), "short7x") == null);
    try std.testing.expect(std.mem.indexOf(u8, captured(), redacted_label) != null);
}

test "operational logs redact a bound secret that JSON-escapes" {
    const io = std.testing.io;
    const secret = "ab\"cdefg";
    bind(io, &.{secret});
    defer unbind();
    startCapture(std.testing.allocator);
    defer stopCapture();

    try logStd(.info, "qq_bot", "token ab\"cdefg here");
    try logInbound(.{
        .kind = .c2c,
        .message_id = "m-quote",
        .content = "token ab\"cdefg here",
        .user_openid = "u1",
    }, true);
    const line = captured();
    try std.testing.expect(std.mem.indexOf(u8, line, secret) == null);
    try std.testing.expect(std.mem.indexOf(u8, line, "ab\\\"cdefg") == null);
    try std.testing.expect(std.mem.indexOf(u8, line, redacted_label) != null);
}

test "logFn drops a line when the writer fails and continues" {
    const io = std.testing.io;
    bind(io, &.{});
    defer unbind();
    startCapture(std.testing.allocator);
    defer stopCapture();
    resetDropped();
    failWrites(true);
    defer failWrites(false);

    logFn(.info, .qq_api_gateway, "hello {s}", .{"world"});
    try std.testing.expectEqual(@as(usize, 0), captured().len);
    try std.testing.expectEqual(@as(u64, 1), droppedCount());

    failWrites(false);
    logFn(.info, .qq_api_gateway, "after drop", .{});
    try std.testing.expect(std.mem.indexOf(u8, captured(), "\"msg\":\"after drop\"") != null);

    try reportDropped();
    try std.testing.expect(std.mem.indexOf(u8, captured(), "\"level\":\"error\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, captured(), "\"event\":\"dropped log lines: 1\"") != null);
    try std.testing.expectEqual(@as(u64, 0), droppedCount());
}

test "send rejection logs include the error code" {
    const io = std.testing.io;
    bind(io, &.{});
    defer unbind();
    startCapture(std.testing.allocator);
    defer stopCapture();

    try logSendRejection(40054004, 200, true);
    const line = std.mem.trim(u8, captured(), "\n");
    try std.testing.expect(std.mem.indexOf(u8, line, "\"event\":\"send rejected\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, line, "\"err_code\":40054004") != null);
    try std.testing.expect(std.mem.indexOf(u8, line, "\"dropped\":true") != null);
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

test "stderr file redirect keeps every operational line" {
    const io = std.testing.io;
    bind(io, &.{});
    defer unbind();
    stopCapture();
    failWrites(false);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(io, "stderr.log", .{});
    defer file.close(io);

    const stderr_fd = Io.File.stderr().handle;
    const saved = try posixDup(stderr_fd);
    defer posixClose(saved);
    try posixDup2(file.handle, stderr_fd);
    defer posixDup2(saved, stderr_fd) catch {};

    try logStd(.info, "qq_bot", "first-operational-line");
    try logStd(.warn, "qq_bot", "second-operational-line");
    try logError("startup failed", error.ConfigNotFound);
    try posixDup2(saved, stderr_fd);

    const contents = try tmp.dir.readFileAlloc(io, "stderr.log", std.testing.allocator, .limited(4096));
    defer std.testing.allocator.free(contents);
    try std.testing.expect(std.mem.indexOf(u8, contents, "\"msg\":\"first-operational-line\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, contents, "\"msg\":\"second-operational-line\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, contents, "\"event\":\"startup failed\"") != null);
    try std.testing.expectEqual(@as(usize, 3), std.mem.count(u8, contents, "\n"));
}

fn posixDup(fd: std.posix.fd_t) !std.posix.fd_t {
    while (true) {
        const rc = std.posix.system.dup(fd);
        switch (std.posix.errno(rc)) {
            .SUCCESS => return @intCast(rc),
            .INTR => continue,
            else => return error.Unexpected,
        }
    }
}

fn posixDup2(old_fd: std.posix.fd_t, new_fd: std.posix.fd_t) !void {
    while (true) {
        const rc = std.posix.system.dup2(old_fd, new_fd);
        switch (std.posix.errno(rc)) {
            .SUCCESS => return,
            .INTR => continue,
            else => return error.Unexpected,
        }
    }
}

fn posixClose(fd: std.posix.fd_t) void {
    _ = std.posix.system.close(fd);
}
