//! Runtime prompts and QQ user copy.
//!
//! DeepSeek prompt templates live in `prompts/`. QQ user-facing templates live
//! in `copy/`. Callers select content through `Key` and fill typed placeholders
//! with `format`.

const std = @import("std");
const catalog = @import("catalog.zig");
const format_impl = @import("format.zig");

pub const Key = catalog.Key;
pub const Entry = catalog.Entry;
pub const entries = catalog.entries;
pub const Args = catalog.Args;
pub const FormatError = format_impl.Error;

pub const path = catalog.path;
pub const placeholders = catalog.placeholders;
pub const text = catalog.text;
pub const entry = catalog.entry;

/// Render `key` with typed placeholder values. The caller owns the returned slice.
pub fn format(
    allocator: std.mem.Allocator,
    comptime key: Key,
    args: Args(key),
) (std.mem.Allocator.Error || FormatError)![]u8 {
    return catalog.formatText(allocator, key, args);
}

test {
    _ = catalog;
    _ = format_impl;
}

test "format fills typed placeholders without leftover markers" {
    const allocator = std.testing.allocator;

    const prompt = try format(allocator, .prompt_system, .{ .bot_name = "helper" });
    defer allocator.free(prompt);
    try std.testing.expect(std.mem.find(u8, prompt, "helper") != null);
    try std.testing.expect(std.mem.find(u8, prompt, "{{") == null);

    const unknown = try format(allocator, .copy_unknown_command, .{ .command = "/nope" });
    defer allocator.free(unknown);
    try std.testing.expect(std.mem.find(u8, unknown, "/nope") != null);
    try std.testing.expect(std.mem.find(u8, unknown, "{{") == null);

    const help = try format(allocator, .copy_help, .{});
    defer allocator.free(help);
    try std.testing.expectEqualStrings(text(.copy_help), help);
}
