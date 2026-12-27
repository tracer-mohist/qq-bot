//! QQ Bot access token acquisition and refresh.
//!
//! The token endpoint may return HTTP 200 with a business `code` on failure.
//! `expires_in` may be a JSON number or a decimal string.

const std = @import("std");

pub const default_api_base = "https://api.bot.qq.com";
pub const refresh_skew_seconds: i64 = 60;

pub const redacted_label = "[redacted]";

pub const Credentials = struct {
    app_id: []const u8,
    client_secret: []const u8,

    pub fn format(self: Credentials, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        try writer.print("Credentials{{ .app_id = {s}, .client_secret = {s} }}", .{
            self.app_id,
            redacted_label,
        });
    }
};

pub const env_id_name = "QQ_BOT_APP_ID";
pub const env_secret_name = "QQ_BOT_APP_SECRET";

fn isBlank(value: []const u8) bool {
    if (value.len == 0) return true;
    for (value) |c| {
        if (!std.ascii.isWhitespace(c)) return false;
    }
    return true;
}

pub fn credentialsFromMap(map: *const std.process.Environ.Map) error{MissingCredentials}!Credentials {
    const app_id = map.get(env_id_name) orelse return error.MissingCredentials;
    const secret = map.get(env_secret_name) orelse return error.MissingCredentials;
    if (isBlank(app_id) or isBlank(secret)) return error.MissingCredentials;
    return .{ .app_id = app_id, .client_secret = secret };
}

pub const Token = struct {
    access_token: []const u8,
    expires_in: u64,

    pub fn format(self: Token, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        try writer.print("Token{{ .access_token = {s}, .expires_in = {d} }}", .{
            redacted_label,
            self.expires_in,
        });
    }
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

/// Replace every occurrence of each secret with `[redacted]`.
/// Empty secrets are ignored so callers can pass optional values.
pub fn redact(allocator: std.mem.Allocator, input: []const u8, secrets: []const []const u8) ![]u8 {
    var current = try allocator.dupe(u8, input);
    errdefer allocator.free(current);
    for (secrets) |secret| {
        if (secret.len == 0) continue;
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

pub fn containsSecret(haystack: []const u8, secrets: []const []const u8) bool {
    for (secrets) |secret| {
        if (secret.len == 0) continue;
        if (std.mem.indexOf(u8, haystack, secret) != null) return true;
    }
    return false;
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
    try map.put(env_secret_name, "   ");
    try std.testing.expectError(error.MissingCredentials, credentialsFromMap(&map));
}

test "parse token business error on HTTP-equivalent body" {
    try std.testing.expectError(error.TokenRejected, parseTokenResponse(std.testing.allocator,
        \\{"code":100016,"message":"invalid appid or secret"}
    ));
    try std.testing.expectError(error.MissingAccessToken, parseTokenResponse(std.testing.allocator,
        \\{"expires_in":"7200"}
    ));
}

test "credentials and token formatters redact secrets" {
    const creds: Credentials = .{
        .app_id = "app-1",
        .client_secret = "super-secret-value",
    };
    var cred_buf: [160]u8 = undefined;
    const cred_text = try std.fmt.bufPrint(&cred_buf, "{f}", .{creds});
    try std.testing.expect(std.mem.indexOf(u8, cred_text, "super-secret-value") == null);
    try std.testing.expect(std.mem.indexOf(u8, cred_text, redacted_label) != null);
    try std.testing.expect(std.mem.indexOf(u8, cred_text, "app-1") != null);

    const tok: Token = .{ .access_token = "tok_live_secret", .expires_in = 7200 };
    var tok_buf: [128]u8 = undefined;
    const tok_text = try std.fmt.bufPrint(&tok_buf, "{f}", .{tok});
    try std.testing.expect(std.mem.indexOf(u8, tok_text, "tok_live_secret") == null);
    try std.testing.expect(std.mem.indexOf(u8, tok_text, redacted_label) != null);
    try std.testing.expect(std.mem.indexOf(u8, tok_text, "7200") != null);
}

test "redact replaces secrets and leaves surrounding text" {
    const raw = "auth QQBot tok_live_secret secret=super-secret-value";
    const cleaned = try redact(std.testing.allocator, raw, &.{
        "tok_live_secret",
        "super-secret-value",
        "",
    });
    defer std.testing.allocator.free(cleaned);
    try std.testing.expect(!containsSecret(cleaned, &.{ "tok_live_secret", "super-secret-value" }));
    try std.testing.expect(std.mem.indexOf(u8, cleaned, "auth QQBot ") != null);
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, cleaned, redacted_label));
}

test "redact handles repeated secrets" {
    const cleaned = try redact(std.testing.allocator, "aa-aa-aa", &.{"aa"});
    defer std.testing.allocator.free(cleaned);
    try std.testing.expectEqualStrings("[redacted]-[redacted]-[redacted]", cleaned);
}
