//! Embedded DeepSeek fixtures for unit tests and downstream mocks.
//!
//! These payloads contain no credentials. Live DeepSeek traffic remains
//! UNVERIFIED.

pub const completion = @embedFile("fixtures/completion.json");
pub const rate_limit = @embedFile("fixtures/rate_limit.json");
pub const sse_completion = @embedFile("fixtures/sse_completion.txt");
pub const tool_calls = @embedFile("fixtures/tool_calls.json");

test "fixtures stay free of credential material" {
    const std = @import("std");
    const samples = [_][]const u8{
        completion,
        rate_limit,
        sse_completion,
        tool_calls,
    };
    for (samples) |sample| {
        try std.testing.expect(std.mem.indexOf(u8, sample, "DEEPSEEK_API_KEY") == null);
        try std.testing.expect(std.mem.indexOf(u8, sample, "Bearer ") == null);
        try std.testing.expect(std.mem.indexOf(u8, sample, "sk-") == null);
        try std.testing.expect(std.mem.indexOf(u8, sample, "unit-test-key") == null);
    }
}

test "fixtures parse as completion, rate-limit, and tool-call payloads" {
    const std = @import("std");
    const types = @import("types.zig");

    var parsed = try std.json.parseFromSlice(types.ChatCompletion, std.testing.allocator, completion, .{
        .ignore_unknown_fields = true,
        .allocate = .alloc_always,
    });
    defer parsed.deinit();
    try std.testing.expectEqualStrings("pong", parsed.value.choices[0].message.content.?);

    var limited = try std.json.parseFromSlice(types.ApiErrorEnvelope, std.testing.allocator, rate_limit, .{
        .ignore_unknown_fields = true,
        .allocate = .alloc_always,
    });
    defer limited.deinit();
    try std.testing.expectEqualStrings("Rate limit reached", limited.value.@"error".message);

    var tools = try std.json.parseFromSlice(types.ChatCompletion, std.testing.allocator, tool_calls, .{
        .ignore_unknown_fields = true,
        .allocate = .alloc_always,
    });
    defer tools.deinit();
    try std.testing.expectEqualStrings("lookup", tools.value.choices[0].message.tool_calls[0].function.name);
    try std.testing.expect(std.mem.indexOf(u8, sse_completion, "data: [DONE]") != null);
}
