//! Embedded protocol fixtures for unit tests and downstream mocks.
//!
//! These payloads contain no credentials. Live QQ traffic remains UNVERIFIED.

pub const token_ok = @embedFile("fixtures/token_ok.json");
pub const token_rejected = @embedFile("fixtures/token_rejected.json");
pub const gateway_hello = @embedFile("fixtures/gateway_hello.json");
pub const gateway_ready = @embedFile("fixtures/gateway_ready.json");
pub const c2c_message_create = @embedFile("fixtures/c2c_message_create.json");
pub const group_at_message_create = @embedFile("fixtures/group_at_message_create.json");
pub const webhook_validation = @embedFile("fixtures/webhook_validation.json");
pub const rest_send_ok = @embedFile("fixtures/rest_send_ok.json");
pub const rest_token_expired = @embedFile("fixtures/rest_token_expired.json");

test "fixtures stay free of credential material" {
    const std = @import("std");
    const samples = [_][]const u8{
        token_ok,
        token_rejected,
        gateway_hello,
        gateway_ready,
        c2c_message_create,
        group_at_message_create,
        webhook_validation,
        rest_send_ok,
        rest_token_expired,
    };
    for (samples) |sample| {
        try std.testing.expect(std.mem.indexOf(u8, sample, "QQ_BOT_APP_SECRET") == null);
        try std.testing.expect(std.mem.indexOf(u8, sample, "clientSecret") == null);
        try std.testing.expect(std.mem.indexOf(u8, sample, "DEEPSEEK_API_KEY") == null);
    }
}
