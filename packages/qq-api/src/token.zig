//! QQ Bot access token acquisition and refresh.
//!
//! The token endpoint may return HTTP 200 with a business `code` on failure.
//! `expires_in` may be a JSON number or a decimal string.

const std = @import("std");

pub const default_api_base = "https://api.bot.qq.com";
pub const refresh_skew_seconds: i64 = 60;

pub const Credentials = struct {
    app_id: []const u8,
    client_secret: []const u8,
};

pub const env_id_name = "QQ_BOT_APP_ID";
pub const env_secret_name = "QQ_BOT_APP_SECRET";

pub fn credentialsFromMap(map: *const std.process.Environ.Map) error{MissingCredentials}!Credentials {
    const app_id = map.get(env_id_name) orelse return error.MissingCredentials;
    const secret = map.get(env_secret_name) orelse return error.MissingCredentials;
    if (app_id.len == 0 or secret.len == 0) return error.MissingCredentials;
    return .{ .app_id = app_id, .client_secret = secret };
}

pub const Token = struct {
    access_token: []const u8,
    expires_in: u64,
};

pub const FetchedToken = struct {
    access_token: []u8,
    expires_in: u64,
};

pub const Error = error{
    TokenRequestFailed,
    TokenRejected,
    InvalidTokenResponse,
    MissingAccessToken,
};

const log = std.log.scoped(.qq_api_token);

pub const Manager = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    http: *std.http.Client,
    api_base: []const u8,
    credentials: Credentials,
    mutex: std.Io.Mutex = .init,
    access_token: ?[]u8 = null,
    expires_at_unix: i64 = 0,

    pub fn deinit(self: *Manager) void {
        if (self.access_token) |token| {
            std.crypto.secureZero(u8, token);
            self.allocator.free(token);
        }
        self.* = undefined;
    }

    pub fn get(self: *Manager) ![]const u8 {
        try self.mutex.lock(self.io);
        defer self.mutex.unlock(self.io);
        if (self.access_token) |token| {
            const now = std.Io.Timestamp.now(self.io, .real).toSeconds();
            if (now + refresh_skew_seconds < self.expires_at_unix) return token;
        }
        try self.refreshLocked();
        return self.access_token.?;
    }

    pub fn forceRefresh(self: *Manager) ![]const u8 {
        try self.mutex.lock(self.io);
        defer self.mutex.unlock(self.io);
        try self.refreshLocked();
        return self.access_token.?;
    }

    fn refreshLocked(self: *Manager) !void {
        const fetched = try fetch(self.allocator, self.http, self.api_base, self.credentials);
        errdefer {
            std.crypto.secureZero(u8, fetched.access_token);
            self.allocator.free(fetched.access_token);
        }
        if (self.access_token) |old| {
            std.crypto.secureZero(u8, old);
            self.allocator.free(old);
        }
        self.access_token = fetched.access_token;
        const now = std.Io.Timestamp.now(self.io, .real).toSeconds();
        self.expires_at_unix = now + @as(i64, @intCast(fetched.expires_in));
        log.info("refreshed access token; expires_in={d}s", .{fetched.expires_in});
    }
};

pub fn fetch(
    allocator: std.mem.Allocator,
    http: *std.http.Client,
    api_base: []const u8,
    credentials: Credentials,
) !FetchedToken {
    var url_buf: [256]u8 = undefined;
    const url = try std.fmt.bufPrint(&url_buf, "{s}/app/getAppAccessToken", .{api_base});

    var payload_writer: std.Io.Writer.Allocating = .init(allocator);
    defer payload_writer.deinit();
    try std.json.Stringify.value(.{
        .appId = credentials.app_id,
        .clientSecret = credentials.client_secret,
    }, .{}, &payload_writer.writer);

    var response_writer: std.Io.Writer.Allocating = .init(allocator);
    defer response_writer.deinit();

    const result = http.fetch(.{
        .location = .{ .url = url },
        .method = .POST,
        .payload = payload_writer.written(),
        .response_writer = &response_writer.writer,
        .headers = .{
            .content_type = .{ .override = "application/json" },
            .user_agent = .{ .override = "qq-api/0.1.0" },
        },
        .keep_alive = true,
    }) catch |err| {
        log.warn("token request failed: {s}", .{@errorName(err)});
        return error.TokenRequestFailed;
    };

    if (result.status != .ok) {
        log.err("token HTTP status {d}", .{@backingInt(result.status)});
        return error.TokenRequestFailed;
    }

    return parseTokenResponse(allocator, response_writer.written());
}

pub fn parseTokenResponse(allocator: std.mem.Allocator, body: []const u8) !FetchedToken {
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, body, .{});
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidTokenResponse;
    const obj = parsed.value.object;

    if (obj.get("code")) |code_val| {
        const code = jsonInt(code_val) orelse return error.InvalidTokenResponse;
        if (code != 0) {
            log.warn("token endpoint rejected credentials; code={d}", .{code});
            return error.TokenRejected;
        }
    }

    const token_val = obj.get("access_token") orelse return error.MissingAccessToken;
    if (token_val != .string or token_val.string.len == 0) return error.MissingAccessToken;
    const expires_val = obj.get("expires_in") orelse return error.InvalidTokenResponse;
    const expires_in = try parseExpiresIn(expires_val);
    return .{
        .access_token = try allocator.dupe(u8, token_val.string),
        .expires_in = expires_in,
    };
}

fn parseExpiresIn(value: std.json.Value) !u64 {
    return switch (value) {
        .integer => |n| if (n <= 0) error.InvalidTokenResponse else @intCast(n),
        .string, .number_string => |s| std.fmt.parseInt(u64, s, 10) catch return error.InvalidTokenResponse,
        else => error.InvalidTokenResponse,
    };
}

fn jsonInt(value: std.json.Value) ?i64 {
    return switch (value) {
        .integer => |n| n,
        .string, .number_string => |s| std.fmt.parseInt(i64, s, 10) catch null,
        else => null,
    };
}

test "parse token success with string expires_in" {
    const parsed = try parseTokenResponse(std.testing.allocator,
        \\{"access_token":"tok_abc","expires_in":"7200"}
    );
    defer {
        std.crypto.secureZero(u8, parsed.access_token);
        std.testing.allocator.free(parsed.access_token);
    }
    try std.testing.expectEqualStrings("tok_abc", parsed.access_token);
    try std.testing.expectEqual(@as(u64, 7200), parsed.expires_in);
}

test "parse token success with numeric expires_in" {
    const parsed = try parseTokenResponse(std.testing.allocator,
        \\{"access_token":"tok_abc","expires_in":7200}
    );
    defer {
        std.crypto.secureZero(u8, parsed.access_token);
        std.testing.allocator.free(parsed.access_token);
    }
    try std.testing.expectEqual(@as(u64, 7200), parsed.expires_in);
}

test "credentialsFromMap reads QQ env names only" {
    var map = std.process.Environ.Map.init(std.testing.allocator);
    defer map.deinit();
    try std.testing.expectError(error.MissingCredentials, credentialsFromMap(&map));
    try map.put(env_id_name, "app-1");
    try map.put(env_secret_name, "secret-1");
    const creds = try credentialsFromMap(&map);
    try std.testing.expectEqualStrings("app-1", creds.app_id);
    try std.testing.expectEqualStrings("secret-1", creds.client_secret);
}

test "parse token business error on HTTP-equivalent body" {
    try std.testing.expectError(error.TokenRejected, parseTokenResponse(std.testing.allocator,
        \\{"code":100016,"message":"invalid appid or secret"}
    ));
    try std.testing.expectError(error.MissingAccessToken, parseTokenResponse(std.testing.allocator,
        \\{"expires_in":"7200"}
    ));
}
