//! Loopback HTTP and WebSocket helpers for the offline harness.
//!
//! Every URL accepted here must target 127.0.0.1. Live QQ or DeepSeek hosts
//! are rejected before a socket is opened.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

pub const loopback_host = "127.0.0.1";

pub const Error = error{
    NotLoopback,
    HeadersOversize,
    HandshakeFailed,
    MessageOversize,
    ConnectionClose,
    UnexpectedOpCode,
} || Allocator.Error || Io.net.IpAddress.ListenError || Io.net.IpAddress.ConnectError || Io.net.Server.AcceptError || Io.Reader.Error || Io.Writer.Error || std.http.Client.FetchError || std.Uri.ParseError;

pub fn listenLoopback(io: Io) !Io.net.Server {
    const address = try Io.net.IpAddress.parse(loopback_host, 0);
    return address.listen(io, .{ .reuse_address = true });
}

pub fn portOf(server: *const Io.net.Server) u16 {
    return server.socket.address.getPort();
}

pub fn httpUrl(allocator: Allocator, port: u16, path: []const u8) ![]u8 {
    return std.fmt.allocPrint(allocator, "http://{s}:{d}{s}", .{ loopback_host, port, path });
}

pub fn wsUrl(allocator: Allocator, port: u16, path: []const u8) ![]u8 {
    return std.fmt.allocPrint(allocator, "ws://{s}:{d}{s}", .{ loopback_host, port, path });
}

pub fn isLoopbackUrl(url: []const u8) bool {
    return std.mem.startsWith(u8, url, "http://127.0.0.1:") or
        std.mem.startsWith(u8, url, "ws://127.0.0.1:");
}

pub fn requireLoopbackUrl(url: []const u8) Error!void {
    if (!isLoopbackUrl(url)) return error.NotLoopback;
    if (std.mem.indexOf(u8, url, "api.sgroup.qq.com") != null) return error.NotLoopback;
    if (std.mem.indexOf(u8, url, "bots.qq.com") != null) return error.NotLoopback;
    if (std.mem.indexOf(u8, url, "api.deepseek.com") != null) return error.NotLoopback;
}

pub const HttpResponse = struct {
    status: std.http.Status,
    body: []u8,

    pub fn deinit(self: *HttpResponse, allocator: Allocator) void {
        allocator.free(self.body);
        self.* = undefined;
    }
};

pub fn fetch(
    allocator: Allocator,
    io: Io,
    method: std.http.Method,
    url: []const u8,
    payload: ?[]const u8,
    extra_headers: []const std.http.Header,
) !HttpResponse {
    try requireLoopbackUrl(url);
    var client: std.http.Client = .{ .allocator = allocator, .io = io };
    defer client.deinit();

    var body: Io.Writer.Allocating = .init(allocator);
    errdefer body.deinit();

    const result = try client.fetch(.{
        .location = .{ .url = url },
        .method = method,
        .payload = payload,
        .extra_headers = extra_headers,
        .response_writer = &body.writer,
        .keep_alive = false,
    });
    return .{
        .status = result.status,
        .body = try body.toOwnedSlice(),
    };
}

pub fn headerValue(request: *const std.http.Server.Request, name: []const u8) ?[]const u8 {
    var it = request.iterateHeaders();
    while (it.next()) |header| {
        if (std.ascii.eqlIgnoreCase(header.name, name)) return header.value;
    }
    return null;
}

pub fn readBody(allocator: Allocator, request: *std.http.Server.Request) ![]u8 {
    var buf: [1024]u8 = undefined;
    const reader = try request.readerExpectContinue(&buf);
    return reader.allocRemaining(allocator, .limited(64 * 1024));
}

pub fn respondJson(request: *std.http.Server.Request, status: std.http.Status, body: []const u8) !void {
    try request.respond(body, .{
        .status = status,
        .keep_alive = false,
        .extra_headers = &.{.{ .name = "content-type", .value = "application/json" }},
    });
}

pub const WsClient = struct {
    io: Io,
    stream: Io.net.Stream,
    recv_buffer: []u8,
    send_buffer: []u8,
    reader: Io.net.Stream.Reader,
    writer: Io.net.Stream.Writer,

    pub fn connect(allocator: Allocator, io: Io, url: []const u8) !WsClient {
        try requireLoopbackUrl(url);
        const uri = try std.Uri.parse(url);
        const port = uri.port orelse return error.HandshakeFailed;
        const host = switch (uri.host orelse return error.HandshakeFailed) {
            .raw => |value| value,
            .percent_encoded => |value| value,
        };
        if (!std.mem.eql(u8, host, loopback_host)) return error.NotLoopback;

        const address = try Io.net.IpAddress.parse(loopback_host, port);
        const stream = try address.connect(io, .{ .mode = .stream });
        errdefer stream.close(io);

        const recv_buffer = try allocator.alloc(u8, 16 * 1024);
        errdefer allocator.free(recv_buffer);
        const send_buffer = try allocator.alloc(u8, 16 * 1024);
        errdefer allocator.free(send_buffer);

        var client: WsClient = .{
            .io = io,
            .stream = stream,
            .recv_buffer = recv_buffer,
            .send_buffer = send_buffer,
            .reader = stream.reader(io, recv_buffer),
            .writer = stream.writer(io, send_buffer),
        };

        const path = switch (uri.path) {
            .raw => |value| if (value.len == 0) "/" else value,
            .percent_encoded => |value| if (value.len == 0) "/" else value,
        };
        try client.handshake(path, port);
        return client;
    }

    pub fn deinit(self: *WsClient, allocator: Allocator) void {
        self.stream.close(self.io);
        allocator.free(self.recv_buffer);
        allocator.free(self.send_buffer);
        self.* = undefined;
    }

    fn handshake(self: *WsClient, path: []const u8, port: u16) !void {
        try self.writer.interface.print(
            "GET {s} HTTP/1.1\r\nHost: {s}:{d}\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n\r\n",
            .{ path, loopback_host, port },
        );
        try self.writer.interface.flush();

        var header_buf: [2048]u8 = undefined;
        var n: usize = 0;
        while (n < header_buf.len) {
            header_buf[n] = try self.reader.interface.takeByte();
            n += 1;
            if (n >= 4 and std.mem.eql(u8, header_buf[n - 4 .. n], "\r\n\r\n")) break;
        } else return error.HeadersOversize;

        if (!std.mem.startsWith(u8, header_buf[0..n], "HTTP/1.1 101")) return error.HandshakeFailed;
    }

    pub fn sendText(self: *WsClient, payload: []const u8) !void {
        try writeMasked(&self.writer.interface, payload, .text);
        try self.writer.interface.flush();
    }

    pub fn sendClose(self: *WsClient) !void {
        try writeMasked(&self.writer.interface, &.{}, .connection_close);
        try self.writer.interface.flush();
    }

    pub fn readText(self: *WsClient, buffer: []u8) ![]u8 {
        while (true) {
            const message = try readServerFrame(&self.reader.interface, buffer);
            switch (message.opcode) {
                .text => return message.data,
                .ping => {
                    try writeMasked(&self.writer.interface, message.data, .pong);
                    try self.writer.interface.flush();
                },
                .pong => {},
                .connection_close => return error.ConnectionClose,
                else => return error.UnexpectedOpCode,
            }
        }
    }
};

const Frame = struct {
    opcode: std.http.Server.WebSocket.Opcode,
    data: []u8,
};

fn writeMasked(writer: *Io.Writer, payload: []const u8, opcode: std.http.Server.WebSocket.Opcode) !void {
    try writer.writeByte(@bitCast(@as(std.http.Server.WebSocket.Header0, .{
        .opcode = opcode,
        .fin = true,
    })));
    const mask = [4]u8{ 0x11, 0x22, 0x33, 0x44 };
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
        else => return error.MessageOversize,
    }
    try writer.writeAll(&mask);
    for (payload, 0..) |byte, i| {
        try writer.writeByte(byte ^ mask[i % 4]);
    }
}

fn readServerFrame(reader: *Io.Reader, buffer: []u8) !Frame {
    const header = try reader.takeArray(2);
    const h0: std.http.Server.WebSocket.Header0 = @bitCast(header[0]);
    const h1: std.http.Server.WebSocket.Header1 = @bitCast(header[1]);
    if (!h0.fin) return error.MessageOversize;
    if (h1.mask) return error.UnexpectedOpCode;

    const len: usize = switch (h1.payload_len) {
        .len16 => try reader.takeInt(u16, .big),
        .len64 => std.math.cast(usize, try reader.takeInt(u64, .big)) orelse return error.MessageOversize,
        else => @backingInt(h1.payload_len),
    };
    if (len > buffer.len) return error.MessageOversize;
    const n = try reader.readSliceShort(buffer[0..len]);
    if (n != len) return error.ConnectionClose;
    return .{ .opcode = h0.opcode, .data = buffer[0..len] };
}

test "loopback URL guard rejects live hosts" {
    try std.testing.expect(isLoopbackUrl("http://127.0.0.1:9/gateway"));
    try std.testing.expect(!isLoopbackUrl("https://api.deepseek.com/chat/completions"));
    try std.testing.expectError(error.NotLoopback, requireLoopbackUrl("https://api.sgroup.qq.com/gateway"));
}
