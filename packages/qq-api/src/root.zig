//! QQ Bot API v2 protocol layer.
//!
//! This package speaks the QQ HTTP APIs, WebSocket gateway, and optional
//! webhook callbacks. It does not depend on DeepSeek, bot content, the
//! application, or repo-check.

const std = @import("std");

pub const sign = @import("sign.zig");
pub const event = @import("event.zig");
pub const token = @import("token.zig");
pub const rest = @import("rest.zig");
pub const webhook = @import("webhook.zig");
pub const gateway = @import("gateway.zig");

pub const package_name = "qq-api";
pub const default_api_base = token.default_api_base;

/// Session owns the HTTP client and token cache used for REST calls.
/// `init` returns a heap-allocated session so interior pointers stay valid.
pub const Session = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    http: std.http.Client,
    tokens: token.Manager,
    api: rest.Client,

    pub fn create(
        allocator: std.mem.Allocator,
        io: std.Io,
        credentials: token.Credentials,
        api_base: []const u8,
    ) !*Session {
        const session = try allocator.create(Session);
        errdefer allocator.destroy(session);
        session.* = .{
            .allocator = allocator,
            .io = io,
            .http = .{ .allocator = allocator, .io = io },
            .tokens = undefined,
            .api = undefined,
        };
        session.tokens = .{
            .allocator = allocator,
            .io = io,
            .http = &session.http,
            .api_base = api_base,
            .credentials = credentials,
        };
        session.api = .{
            .allocator = allocator,
            .io = io,
            .http = &session.http,
            .tokens = &session.tokens,
            .api_base = api_base,
        };
        return session;
    }

    pub fn destroy(self: *Session) void {
        const allocator = self.allocator;
        self.tokens.deinit();
        self.http.deinit();
        allocator.destroy(self);
    }
};

test "package root is named" {
    try std.testing.expectEqualStrings("qq-api", package_name);
}

test {
    std.testing.refAllDecls(@This());
    _ = sign;
    _ = event;
    _ = token;
    _ = rest;
    _ = webhook;
    _ = gateway;
}
