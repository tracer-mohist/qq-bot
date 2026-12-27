//! Ed25519 helpers for QQ Bot webhook signatures.
//!
//! QQ derives a 32-byte seed by repeating the bot secret until it is at least
//! 32 bytes, then truncating. Incoming callbacks sign `timestamp || body`.
//! Callback URL validation signs `event_ts || plain_token`.

const std = @import("std");
const Ed25519 = std.crypto.sign.Ed25519;

pub const seed_length = Ed25519.KeyPair.seed_length;
pub const signature_length = Ed25519.Signature.encoded_length;
pub const signature_hex_length = signature_length * 2;

pub const Error = error{
    EmptySecret,
    InvalidSignatureEncoding,
    InvalidSignatureLength,
    SignatureRejected,
    OutOfMemory,
};

pub fn isBlankSecret(secret: []const u8) bool {
    if (secret.len == 0) return true;
    for (secret) |c| {
        if (!std.ascii.isWhitespace(c)) return false;
    }
    return true;
}

pub fn deriveSeed(secret: []const u8) Error![seed_length]u8 {
    if (isBlankSecret(secret)) return error.EmptySecret;
    var seed: [seed_length]u8 = undefined;
    for (&seed, 0..) |*byte, i| byte.* = secret[i % secret.len];
    return seed;
}

pub fn keyPairFromSecret(secret: []const u8) Error!Ed25519.KeyPair {
    const seed = try deriveSeed(secret);
    return Ed25519.KeyPair.generateDeterministic(seed) catch return error.SignatureRejected;
}

pub fn publicKeyBytes(secret: []const u8) Error![Ed25519.PublicKey.encoded_length]u8 {
    const kp = try keyPairFromSecret(secret);
    return kp.public_key.toBytes();
}

fn signedMessage(allocator: std.mem.Allocator, timestamp: []const u8, body: []const u8, stack: []u8) Error![]u8 {
    const total = timestamp.len + body.len;
    const buf = if (total <= stack.len) stack[0..total] else try allocator.alloc(u8, total);
    @memcpy(buf[0..timestamp.len], timestamp);
    @memcpy(buf[timestamp.len..], body);
    return buf;
}

/// Sign `timestamp || body` and return lowercase hex.
/// Messages longer than 4096 bytes allocate from `allocator`.
pub fn signHex(
    allocator: std.mem.Allocator,
    secret: []const u8,
    timestamp: []const u8,
    body: []const u8,
    out_hex: *[signature_hex_length]u8,
) Error!void {
    const kp = try keyPairFromSecret(secret);
    var stack: [4096]u8 = undefined;
    const buf = try signedMessage(allocator, timestamp, body, &stack);
    defer if (buf.len > stack.len) allocator.free(buf);
    const sig = kp.sign(buf, null) catch return error.SignatureRejected;
    out_hex.* = std.fmt.bytesToHex(sig.toBytes(), .lower);
}

pub fn signValidation(
    allocator: std.mem.Allocator,
    secret: []const u8,
    event_ts: []const u8,
    plain_token: []const u8,
    out_hex: *[signature_hex_length]u8,
) Error!void {
    return signHex(allocator, secret, event_ts, plain_token, out_hex);
}

pub fn verify(
    allocator: std.mem.Allocator,
    secret: []const u8,
    timestamp: []const u8,
    body: []const u8,
    signature_hex: []const u8,
) Error!void {
    if (signature_hex.len != signature_hex_length) return error.InvalidSignatureLength;
    var sig_bytes: [signature_length]u8 = undefined;
    _ = std.fmt.hexToBytes(&sig_bytes, signature_hex) catch return error.InvalidSignatureEncoding;
    // Official samples reject signatures whose high 3 bits of the last byte are set.
    if (sig_bytes[signature_length - 1] & 224 != 0) return error.SignatureRejected;

    const kp = try keyPairFromSecret(secret);
    var stack: [4096]u8 = undefined;
    const buf = try signedMessage(allocator, timestamp, body, &stack);
    defer if (buf.len > stack.len) allocator.free(buf);

    const sig = Ed25519.Signature.fromBytes(sig_bytes);
    sig.verify(buf, kp.public_key) catch return error.SignatureRejected;
}

test "deriveSeed matches official repeat rule" {
    const seed = try deriveSeed("naOC0ocQE3shWLAfffVLB1rhYPG7");
    try std.testing.expectEqualStrings("naOC0ocQE3shWLAfffVLB1rhYPG7naOC", &seed);
}

test "public key matches official demo" {
    const pk = try publicKeyBytes("naOC0ocQE3shWLAfffVLB1rhYPG7");
    const expected = [_]u8{ 215, 195, 98, 254, 120, 174, 248, 31, 242, 50, 135, 180, 147, 98, 139, 93, 176, 42, 60, 79, 227, 11, 33, 94, 77, 25, 96, 155, 93, 118, 103, 58 };
    try std.testing.expectEqualSlices(u8, &expected, &pk);
}

test "validation signature matches official webhook example" {
    var hex: [signature_hex_length]u8 = undefined;
    try signValidation(std.testing.allocator, "DG5g3B4j9X2KOErG", "1725442341", "Arq0D5A61EgUu4OxUvOp", &hex);
    try std.testing.expectEqualStrings(
        "87befc99c42c651b3aac0278e71ada338433ae26fcb24307bdc5ad38c1adc2d01bcfcadc0842edac85e85205028a1132afe09280305f13aa6909ffc2d652c706",
        &hex,
    );
}

test "verify accepts a signature produced by signHex" {
    const secret = "naOC0ocQE3shWLAfffVLB1rhYPG7";
    const ts = "1725442341";
    const body = "{ \"op\": 0,\"d\": {}, \"t\": \"GATEWAY_EVENT_NAME\"}";
    var hex: [signature_hex_length]u8 = undefined;
    try signHex(std.testing.allocator, secret, ts, body, &hex);
    try verify(std.testing.allocator, secret, ts, body, &hex);
}

test "verify rejects tampered body" {
    const secret = "naOC0ocQE3shWLAfffVLB1rhYPG7";
    var hex: [signature_hex_length]u8 = undefined;
    try signHex(std.testing.allocator, secret, "1725442341", "{\"op\":0}", &hex);
    try std.testing.expectError(error.SignatureRejected, verify(std.testing.allocator, secret, "1725442341", "{\"op\":1}", &hex));
}

test "verify rejects bad hex and empty secret" {
    try std.testing.expectError(error.EmptySecret, deriveSeed(""));
    try std.testing.expectError(error.EmptySecret, deriveSeed("   \t"));
    try std.testing.expectError(error.InvalidSignatureLength, verify(std.testing.allocator, "secret", "1", "{}", "abcd"));
    const long: [128]u8 = @splat('z');
    try std.testing.expectError(error.InvalidSignatureEncoding, verify(std.testing.allocator, "secretsecretsecretsecretsecret12", "1", "{}", &long));
}

test "verify rejects truncated hex wrong secret and high bits" {
    const secret = "naOC0ocQE3shWLAfffVLB1rhYPG7";
    const ts = "1725442341";
    const body = "{\"op\":0}";
    var hex: [signature_hex_length]u8 = undefined;
    try signHex(std.testing.allocator, secret, ts, body, &hex);

    try std.testing.expectError(error.InvalidSignatureLength, verify(std.testing.allocator, secret, ts, body, hex[0..64]));
    try std.testing.expectError(error.SignatureRejected, verify(std.testing.allocator, "other-secret-value-32bytes!!", ts, body, &hex));
    try std.testing.expectError(error.SignatureRejected, verify(std.testing.allocator, secret, "1725442342", body, &hex));

    var raw: [signature_length]u8 = undefined;
    _ = try std.fmt.hexToBytes(&raw, &hex);
    raw[signature_length - 1] |= 0b11100000;
    const flipped = std.fmt.bytesToHex(raw, .lower);
    try std.testing.expectError(error.SignatureRejected, verify(std.testing.allocator, secret, ts, body, &flipped));
}

test "long signed messages use the caller allocator" {
    const secret = "naOC0ocQE3shWLAfffVLB1rhYPG7";
    const ts = "1725442341";
    const body = try std.testing.allocator.alloc(u8, 5000);
    defer std.testing.allocator.free(body);
    @memset(body, 'a');
    var hex: [signature_hex_length]u8 = undefined;
    try signHex(std.testing.allocator, secret, ts, body, &hex);
    try verify(std.testing.allocator, secret, ts, body, &hex);
}

test "published 2024 event signature sample does not verify" {
    // Current QQ sign.html (updated 2024-09-12) still lists this hex for the
    // given secret, body, and timestamp. Zig 0.17.1 Ed25519 rejects that tuple.
    // The same page's seed and public-key demo does match. The webhook
    // validation sample also verifies. Live QQ callbacks remain UNVERIFIED.
    const secret = "naOC0ocQE3shWLAfffVLB1rhYPG7";
    const body = "{ \"op\": 0,\"d\": {}, \"t\": \"GATEWAY_EVENT_NAME\"}";
    const published = "865ad13a61752ca65e26bde6676459cd36cf1be609375b37bd62af366e1dc25a8dc789ba7f14e017ada3d554c671a911bfdf075ba54835b23391d509579ed002";
    var computed: [signature_hex_length]u8 = undefined;
    try signHex(std.testing.allocator, secret, "1725442341", body, &computed);
    try std.testing.expect(!std.mem.eql(u8, &computed, published));
    try verify(std.testing.allocator, secret, "1725442341", body, &computed);
    try std.testing.expectError(error.SignatureRejected, verify(std.testing.allocator, secret, "1725442341", body, published));
}
