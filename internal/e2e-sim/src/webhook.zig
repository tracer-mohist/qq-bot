//! Offline webhook signature fixtures.
//!
//! The secret here is a local fixture value, never a live QQ credential.
//! Live webhook verification remains UNVERIFIED.

const std = @import("std");
const Ed25519 = std.crypto.sign.Ed25519;

pub const fixture_secret = "e2e-webhook-fixture-secret";
pub const fixture_timestamp = "1725442341";
pub const fixture_plain_token = "Arq0D5A61EgUu4OxUvOp";
pub const validation_body = "{\"d\":{\"plain_token\":\"Arq0D5A61EgUu4OxUvOp\",\"event_ts\":\"1725442341\"},\"op\":13}";

pub fn seedFromSecret(secret: []const u8) [32]u8 {
    var seed: [32]u8 = undefined;
    var i: usize = 0;
    while (i < seed.len) : (i += 1) {
        seed[i] = secret[i % secret.len];
    }
    return seed;
}

pub fn sign(secret: []const u8, timestamp: []const u8, body: []const u8) ![Ed25519.Signature.encoded_length]u8 {
    const key_pair = try Ed25519.KeyPair.generateDeterministic(seedFromSecret(secret));
    var msg: std.ArrayList(u8) = .empty;
    defer msg.deinit(std.heap.page_allocator);
    try msg.appendSlice(std.heap.page_allocator, timestamp);
    try msg.appendSlice(std.heap.page_allocator, body);
    const signature = try key_pair.sign(msg.items, null);
    return signature.toBytes();
}

pub fn verify(secret: []const u8, timestamp: []const u8, body: []const u8, signature_bytes: [Ed25519.Signature.encoded_length]u8) bool {
    const key_pair = Ed25519.KeyPair.generateDeterministic(seedFromSecret(secret)) catch return false;
    var msg_buf: [512]u8 = undefined;
    if (timestamp.len + body.len > msg_buf.len) return false;
    @memcpy(msg_buf[0..timestamp.len], timestamp);
    @memcpy(msg_buf[timestamp.len .. timestamp.len + body.len], body);
    const signature = Ed25519.Signature.fromBytes(signature_bytes);
    signature.verify(msg_buf[0 .. timestamp.len + body.len], key_pair.public_key) catch return false;
    if (signature_bytes[signature_bytes.len - 1] & 0b1110_0000 != 0) return false;
    return true;
}

test "webhook signature fixture accepts a matching body" {
    const signature = try sign(fixture_secret, fixture_timestamp, validation_body);
    try std.testing.expect(verify(fixture_secret, fixture_timestamp, validation_body, signature));
}

test "webhook signature fixture rejects truncated body and wrong key" {
    const signature = try sign(fixture_secret, fixture_timestamp, validation_body);
    try std.testing.expect(!verify(fixture_secret, fixture_timestamp, validation_body[0 .. validation_body.len - 1], signature));
    try std.testing.expect(!verify("wrong-fixture-key", fixture_timestamp, validation_body, signature));
}

test "op 13 validation vector uses the fixture secret" {
    var msg: [128]u8 = undefined;
    const signed = try std.fmt.bufPrint(&msg, "{s}{s}", .{ fixture_timestamp, fixture_plain_token });
    const signature = try sign(fixture_secret, fixture_timestamp, fixture_plain_token);
    try std.testing.expect(verify(fixture_secret, fixture_timestamp, fixture_plain_token, signature));
    try std.testing.expect(signed.len == fixture_timestamp.len + fixture_plain_token.len);
}
