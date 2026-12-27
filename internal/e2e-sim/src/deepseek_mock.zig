//! Loopback mock of DeepSeek Chat Completions with JSON and SSE modes.
//!
//! Responses are scripted by the test. Live DeepSeek behavior is UNVERIFIED.
//! The server never contacts `https://api.deepseek.com`.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const net = @import("net.zig");

pub const dummy_token = "e2e-model-token";

pub const Script = union(enum) {
    json: []const u8,
    sse: []const []const u8,
    invalid_json,
    http_error: std.http.Status,
};

pub const Mock = struct {
    allocator: Allocator,
    io: Io,
    server: Io.net.Server,
    thread: ?std.Thread = null,
    stop: std.atomic.Value(bool) = .init(false),
    mutex: Io.Mutex = .init,
    scripts: std.ArrayList(Script) = .empty,
    default_text: []const u8 = "The tavern door creaks open.",
    requests: std.ArrayList([]u8) = .empty,
    calls: std.atomic.Value(u32) = .init(0),
    saw_auth: std.atomic.Value(bool) = .init(false),
    workers: std.ArrayList(std.Thread) = .empty,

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
        self.thread = try std.Thread.spawn(.{}, serveLoop, .{self});
    }

    pub fn deinit(self: *Mock) void {
        self.stop.store(true, .seq_cst);
        if (self.thread) |thread| {
            unblock(self);
            thread.join();
        }
        self.mutex.lockUncancelable(self.io);
        for (self.workers.items) |worker| worker.join();
        self.workers.deinit(self.allocator);
        self.scripts.deinit(self.allocator);
        for (self.requests.items) |body| self.allocator.free(body);
        self.requests.deinit(self.allocator);
        self.mutex.unlock(self.io);
        self.server.deinit(self.io);
        self.* = undefined;
    }

    pub fn baseUrl(self: *const Mock, allocator: Allocator) ![]u8 {
        return net.httpUrl(allocator, self.port(), "");
    }

    pub fn enqueue(self: *Mock, script: Script) !void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        try self.scripts.append(self.allocator, script);
    }

    pub fn lastRequest(self: *Mock) ?[]const u8 {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.requests.items.len == 0) return null;
        return self.requests.items[self.requests.items.len - 1];
    }

    fn nextScript(self: *Mock) Script {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.scripts.items.len == 0) return .{ .json = self.default_text };
        return self.scripts.orderedRemove(0);
    }
};

fn unblock(mock: *Mock) void {
    const addr = Io.net.IpAddress.parse(net.loopback_host, mock.port()) catch return;
    if (addr.connect(mock.io, .{ .mode = .stream })) |stream| {
        stream.close(mock.io);
    } else |_| {}
}

fn serveLoop(mock: *Mock) void {
    while (!mock.stop.load(.seq_cst)) {
        const stream = mock.server.accept(mock.io) catch return;
        if (mock.stop.load(.seq_cst)) {
            stream.close(mock.io);
            return;
        }
        const worker = std.Thread.spawn(.{}, handleOwned, .{ mock, stream }) catch {
            stream.close(mock.io);
            continue;
        };
        mock.mutex.lockUncancelable(mock.io);
        mock.workers.append(mock.allocator, worker) catch {
            mock.mutex.unlock(mock.io);
            worker.join();
            continue;
        };
        mock.mutex.unlock(mock.io);
    }
}

fn handleOwned(mock: *Mock, stream: Io.net.Stream) void {
    defer stream.close(mock.io);
    handleConnection(mock, stream) catch {};
}

fn handleConnection(mock: *Mock, stream: Io.net.Stream) !void {
    var recv_buffer: [8192]u8 = undefined;
    var send_buffer: [8192]u8 = undefined;
    var reader = stream.reader(mock.io, &recv_buffer);
    var writer = stream.writer(mock.io, &send_buffer);
    var http_server = std.http.Server.init(&reader.interface, &writer.interface);

    while (!mock.stop.load(.seq_cst)) {
        var request = http_server.receiveHead() catch return;
        const method = request.head.method;
        var target_buf: [256]u8 = undefined;
        if (request.head.target.len > target_buf.len) return;
        @memcpy(target_buf[0..request.head.target.len], request.head.target);
        const target = target_buf[0..request.head.target.len];
        if (net.headerValue(&request, "authorization")) |auth| {
            if (std.mem.indexOf(u8, auth, dummy_token) != null) mock.saw_auth.store(true, .seq_cst);
        }

        const body = try net.readBody(mock.allocator, &request);
        mock.mutex.lockUncancelable(mock.io);
        mock.requests.append(mock.allocator, mock.allocator.dupe(u8, body) catch {
            mock.mutex.unlock(mock.io);
            mock.allocator.free(body);
            return;
        }) catch {
            mock.mutex.unlock(mock.io);
            mock.allocator.free(body);
            return;
        };
        mock.mutex.unlock(mock.io);
        _ = mock.calls.fetchAdd(1, .seq_cst);

        if (method != .POST or !isChatCompletions(target)) {
            try net.respondJson(&request, .not_found, "{\"error\":{\"message\":\"not found\"}}");
            continue;
        }

        const stream_mode = std.mem.indexOf(u8, body, "\"stream\":true") != null;
        const script = mock.nextScript();
        switch (script) {
            .http_error => |status| {
                try net.respondJson(&request, status, "{\"error\":{\"message\":\"scripted failure\"}}");
            },
            .invalid_json => {
                try request.respond("{not-json", .{
                    .status = .ok,
                    .keep_alive = false,
                    .extra_headers = &.{.{ .name = "content-type", .value = "application/json" }},
                });
            },
            .json => |text| {
                if (stream_mode) {
                    try writeSse(&request, &.{text});
                } else {
                    const payload = try jsonCompletion(mock.allocator, text);
                    defer mock.allocator.free(payload);
                    try net.respondJson(&request, .ok, payload);
                }
            },
            .sse => |chunks| try writeSse(&request, chunks),
        }
        mock.allocator.free(body);
    }
}

fn isChatCompletions(target: []const u8) bool {
    const path = if (std.mem.indexOf(u8, target, "://")) |_| blk: {
        const after_scheme = target[(std.mem.indexOf(u8, target, "://").? + 3)..];
        const slash = std.mem.indexOfScalar(u8, after_scheme, '/') orelse return false;
        break :blk after_scheme[slash..];
    } else target;
    const trimmed = if (std.mem.indexOfScalar(u8, path, '?')) |q| path[0..q] else path;
    return std.mem.eql(u8, trimmed, "/chat/completions");
}

fn jsonCompletion(allocator: Allocator, text: []const u8) ![]u8 {
    return std.fmt.allocPrint(allocator,
        \\{{"id":"cmpl-e2e","object":"chat.completion","created":1,"model":"deepseek-flash","choices":[{{"index":0,"finish_reason":"stop","message":{{"role":"assistant","content":{f}}}}}]}}
    , .{std.json.fmt(text, .{})});
}

fn writeSse(request: *std.http.Server.Request, chunks: []const []const u8) !void {
    var body_writer = try request.respondStreaming(&.{}, .{
        .respond_options = .{
            .keep_alive = false,
            .extra_headers = &.{.{ .name = "content-type", .value = "text/event-stream" }},
        },
    });
    try body_writer.flush();
    for (chunks) |chunk| {
        const payload = try std.fmt.allocPrint(
            std.heap.page_allocator,
            "data: {{\"id\":\"cmpl-e2e\",\"choices\":[{{\"index\":0,\"delta\":{{\"content\":{f}}},\"finish_reason\":null}}]}}\n\n",
            .{std.json.fmt(chunk, .{})},
        );
        defer std.heap.page_allocator.free(payload);
        try body_writer.writer.writeAll(payload);
        try body_writer.flush();
    }
    try body_writer.writer.writeAll("data: [DONE]\n\n");
    try body_writer.end();
}

test "deepseek mock url is loopback" {
    var mock = try Mock.start(std.testing.allocator, std.testing.io);
    defer mock.deinit();
    const url = try mock.baseUrl(std.testing.allocator);
    defer std.testing.allocator.free(url);
    try std.testing.expect(net.isLoopbackUrl(url));
}
