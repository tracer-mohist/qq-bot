//! Incremental Server-Sent Events parser.
//!
//! Network reads are not event boundaries. This parser accepts arbitrary
//! chunk sizes, including one byte at a time, and emits complete events only
//! after a blank line.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const ParseError = error{
    EventTooLarge,
} || Allocator.Error;

pub const default_max_buffer_bytes: usize = 1024 * 1024;

/// One dispatched SSE event. Field slices are owned by the parser and stay
/// valid until the next `feed`, `next`, or `deinit` call.
pub const Event = struct {
    event: []const u8,
    data: []const u8,
    id: ?[]const u8,
    retry_ms: ?u64,
};

pub const Parser = struct {
    allocator: Allocator,
    buffer: std.ArrayList(u8) = .empty,
    scan_offset: usize = 0,
    max_buffer_bytes: usize = default_max_buffer_bytes,

    event_type: std.ArrayList(u8) = .empty,
    data: std.ArrayList(u8) = .empty,
    last_id: std.ArrayList(u8) = .empty,
    retry_ms: ?u64 = null,
    saw_data_field: bool = false,
    saw_event_field: bool = false,

    dispatched_event: std.ArrayList(u8) = .empty,
    dispatched_data: std.ArrayList(u8) = .empty,
    dispatched_id: std.ArrayList(u8) = .empty,
    dispatched_retry_ms: ?u64 = null,
    dispatched_has_id: bool = false,

    pub fn init(allocator: Allocator) Parser {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *Parser) void {
        self.buffer.deinit(self.allocator);
        self.event_type.deinit(self.allocator);
        self.data.deinit(self.allocator);
        self.last_id.deinit(self.allocator);
        self.dispatched_event.deinit(self.allocator);
        self.dispatched_data.deinit(self.allocator);
        self.dispatched_id.deinit(self.allocator);
        self.* = undefined;
    }

    /// Append a newly received byte chunk. The chunk may start or end anywhere,
    /// including inside a line ending or a UTF-8 sequence.
    pub fn feed(self: *Parser, chunk: []const u8) ParseError!void {
        if (chunk.len == 0) return;
        if (self.buffer.items.len + chunk.len > self.max_buffer_bytes) {
            return error.EventTooLarge;
        }
        try self.buffer.appendSlice(self.allocator, chunk);
    }

    /// Return the next complete event, or `null` if more bytes are needed.
    pub fn next(self: *Parser) ParseError!?Event {
        while (self.takeLine()) |line| {
            if (line.len == 0) {
                if (try self.dispatch()) |event| {
                    self.dropConsumedPrefix();
                    return event;
                }
                continue;
            }
            try self.consumeLine(line);
        }
        self.dropConsumedPrefix();
        return null;
    }

    fn takeLine(self: *Parser) ?[]const u8 {
        const bytes = self.buffer.items;
        var i = self.scan_offset;
        while (i < bytes.len) : (i += 1) {
            const c = bytes[i];
            if (c == '\n') {
                const line = bytes[self.scan_offset..i];
                self.scan_offset = i + 1;
                return line;
            }
            if (c == '\r') {
                if (i + 1 == bytes.len) {
                    // Wait to see whether the next byte is `\n`.
                    return null;
                }
                const line = bytes[self.scan_offset..i];
                self.scan_offset = if (bytes[i + 1] == '\n') i + 2 else i + 1;
                return line;
            }
        }
        return null;
    }

    fn dropConsumedPrefix(self: *Parser) void {
        if (self.scan_offset == 0) return;
        const remaining = self.buffer.items.len - self.scan_offset;
        if (remaining > 0) {
            std.mem.copyForwards(
                u8,
                self.buffer.items[0..remaining],
                self.buffer.items[self.scan_offset..],
            );
        }
        self.buffer.items.len = remaining;
        self.scan_offset = 0;
    }

    fn consumeLine(self: *Parser, line: []const u8) ParseError!void {
        if (line[0] == ':') return;

        const colon = std.mem.findScalar(u8, line, ':');
        const field = if (colon) |idx| line[0..idx] else line;
        var value: []const u8 = if (colon) |idx| line[idx + 1 ..] else "";
        if (value.len > 0 and value[0] == ' ') value = value[1..];

        if (std.mem.eql(u8, field, "event")) {
            self.event_type.clearRetainingCapacity();
            try self.event_type.appendSlice(self.allocator, value);
            self.saw_event_field = true;
        } else if (std.mem.eql(u8, field, "data")) {
            if (self.saw_data_field) try self.data.append(self.allocator, '\n');
            try self.data.appendSlice(self.allocator, value);
            self.saw_data_field = true;
        } else if (std.mem.eql(u8, field, "id")) {
            if (std.mem.findScalar(u8, value, 0) == null) {
                self.last_id.clearRetainingCapacity();
                try self.last_id.appendSlice(self.allocator, value);
            }
        } else if (std.mem.eql(u8, field, "retry")) {
            if (value.len > 0 and allDigits(value)) {
                self.retry_ms = std.fmt.parseInt(u64, value, 10) catch self.retry_ms;
            }
        }
    }

    fn dispatch(self: *Parser) ParseError!?Event {
        defer self.resetEventFields();
        if (!self.saw_data_field and !self.saw_event_field) return null;

        self.dispatched_event.clearRetainingCapacity();
        if (self.event_type.items.len > 0) {
            try self.dispatched_event.appendSlice(self.allocator, self.event_type.items);
        } else {
            try self.dispatched_event.appendSlice(self.allocator, "message");
        }

        self.dispatched_data.clearRetainingCapacity();
        try self.dispatched_data.appendSlice(self.allocator, self.data.items);

        self.dispatched_id.clearRetainingCapacity();
        self.dispatched_has_id = self.last_id.items.len > 0;
        if (self.dispatched_has_id) {
            try self.dispatched_id.appendSlice(self.allocator, self.last_id.items);
        }

        self.dispatched_retry_ms = self.retry_ms;

        return .{
            .event = self.dispatched_event.items,
            .data = self.dispatched_data.items,
            .id = if (self.dispatched_has_id) self.dispatched_id.items else null,
            .retry_ms = self.dispatched_retry_ms,
        };
    }

    fn resetEventFields(self: *Parser) void {
        self.event_type.clearRetainingCapacity();
        self.data.clearRetainingCapacity();
        self.saw_data_field = false;
        self.saw_event_field = false;
    }
};

fn allDigits(value: []const u8) bool {
    for (value) |c| {
        if (c < '0' or c > '9') return false;
    }
    return true;
}

const testing = std.testing;

fn collectEvents(parser: *Parser, allocator: Allocator) !std.ArrayList([]u8) {
    var out: std.ArrayList([]u8) = .empty;
    errdefer {
        for (out.items) |item| allocator.free(item);
        out.deinit(allocator);
    }
    while (try parser.next()) |event| {
        try out.append(allocator, try allocator.dupe(u8, event.data));
    }
    return out;
}

test "parses a complete DeepSeek-style stream in one chunk" {
    var parser = Parser.init(testing.allocator);
    defer parser.deinit();

    try parser.feed(
        \\data: {"choices":[{"delta":{"content":"Hello"}}]}
        \\
        \\data: {"choices":[{"delta":{"content":" world"}}]}
        \\
        \\data: [DONE]
        \\
        \\
    );

    const first = (try parser.next()).?;
    try testing.expectEqualStrings("message", first.event);
    try testing.expectEqualStrings("{\"choices\":[{\"delta\":{\"content\":\"Hello\"}}]}", first.data);

    const second = (try parser.next()).?;
    try testing.expectEqualStrings("{\"choices\":[{\"delta\":{\"content\":\" world\"}}]}", second.data);

    const done = (try parser.next()).?;
    try testing.expectEqualStrings("[DONE]", done.data);
    try testing.expect((try parser.next()) == null);
}

test "reconstructs events when fed one byte at a time" {
    const stream =
        "data: {\"n\":1}\n\n" ++
        ": keep-alive\n\n" ++
        "data: {\"n\":2}\r\n\r\n" ++
        "data: [DONE]\n\n";

    var parser = Parser.init(testing.allocator);
    defer parser.deinit();

    var collected: std.ArrayList([]u8) = .empty;
    defer {
        for (collected.items) |item| testing.allocator.free(item);
        collected.deinit(testing.allocator);
    }

    for (stream) |byte| {
        try parser.feed(&.{byte});
        while (try parser.next()) |event| {
            try collected.append(testing.allocator, try testing.allocator.dupe(u8, event.data));
        }
    }

    try testing.expectEqual(@as(usize, 3), collected.items.len);
    try testing.expectEqualStrings("{\"n\":1}", collected.items[0]);
    try testing.expectEqualStrings("{\"n\":2}", collected.items[1]);
    try testing.expectEqualStrings("[DONE]", collected.items[2]);
}

test "handles every split position of a multi-event stream" {
    const stream =
        ": keep-alive\r\n" ++
        "\r\n" ++
        "data: {\"delta\":\"A\"}\r\n" ++
        "\r\n" ++
        "data: {\"delta\":\"B\"}\n" ++
        "\n" ++
        "data: [DONE]\n" ++
        "\n";

    var split: usize = 0;
    while (split <= stream.len) : (split += 1) {
        var parser = Parser.init(testing.allocator);
        defer parser.deinit();

        try parser.feed(stream[0..split]);
        var collected = try collectEvents(&parser, testing.allocator);
        defer {
            for (collected.items) |item| testing.allocator.free(item);
            collected.deinit(testing.allocator);
        }

        try parser.feed(stream[split..]);
        while (try parser.next()) |event| {
            try collected.append(testing.allocator, try testing.allocator.dupe(u8, event.data));
        }

        try testing.expectEqual(@as(usize, 3), collected.items.len);
        try testing.expectEqualStrings("{\"delta\":\"A\"}", collected.items[0]);
        try testing.expectEqualStrings("{\"delta\":\"B\"}", collected.items[1]);
        try testing.expectEqualStrings("[DONE]", collected.items[2]);
    }
}

test "joins multiple data lines and keeps a leading space only after the colon" {
    var parser = Parser.init(testing.allocator);
    defer parser.deinit();

    try parser.feed("data: hello\ndata:world\ndata:  padded\n\n");
    const event = (try parser.next()).?;
    try testing.expectEqualStrings("hello\nworld\n padded", event.data);
}

test "ignores comments and unknown fields, including keep-alive comments" {
    var parser = Parser.init(testing.allocator);
    defer parser.deinit();

    try parser.feed(": keep-alive\n\n:another comment\nevent: ping\n");
    try parser.feed("id: 7\nretry: 1500\ndata: ok\nfoo: bar\n\n");
    const event = (try parser.next()).?;
    try testing.expectEqualStrings("ping", event.event);
    try testing.expectEqualStrings("ok", event.data);
    try testing.expectEqualStrings("7", event.id.?);
    try testing.expectEqual(@as(?u64, 1500), event.retry_ms);
}

test "does not emit an event for a comment-only block" {
    var parser = Parser.init(testing.allocator);
    defer parser.deinit();
    try parser.feed(": keep-alive\n\n");
    try testing.expect((try parser.next()) == null);
}

test "treats a trailing CR as incomplete until the next byte arrives" {
    var parser = Parser.init(testing.allocator);
    defer parser.deinit();

    try parser.feed("data: hi\r");
    try testing.expect((try parser.next()) == null);
    try parser.feed("\n\r\n");
    const event = (try parser.next()).?;
    try testing.expectEqualStrings("hi", event.data);
}

test "rejects a stream that exceeds the configured buffer budget" {
    var parser = Parser.init(testing.allocator);
    defer parser.deinit();
    parser.max_buffer_bytes = 8;
    try testing.expectError(error.EventTooLarge, parser.feed("0123456789"));
}

test "reconstructs a tool-call SSE payload at every split position" {
    const stream =
        "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{" ++
        "\"index\":0,\"id\":\"call_1\"}]}}]}\n\n" ++
        "data: [DONE]\n\n";
    var split: usize = 0;
    while (split <= stream.len) : (split += 1) {
        var parser = Parser.init(testing.allocator);
        defer parser.deinit();
        try parser.feed(stream[0..split]);
        var collected = try collectEvents(&parser, testing.allocator);
        defer {
            for (collected.items) |item| testing.allocator.free(item);
            collected.deinit(testing.allocator);
        }
        try parser.feed(stream[split..]);
        while (try parser.next()) |event| {
            try collected.append(testing.allocator, try testing.allocator.dupe(u8, event.data));
        }
        try testing.expectEqual(@as(usize, 2), collected.items.len);
        try testing.expect(std.mem.indexOf(u8, collected.items[0], "call_1") != null);
        try testing.expectEqualStrings("[DONE]", collected.items[1]);
    }
}

test "preserves UTF-8 split across chunk boundaries" {
    const payload = "data: 你好\n\n";
    var parser = Parser.init(testing.allocator);
    defer parser.deinit();

    try parser.feed(payload[0..8]);
    try testing.expect((try parser.next()) == null);
    try parser.feed(payload[8..]);
    const event = (try parser.next()).?;
    try testing.expectEqualStrings("你好", event.data);
}
