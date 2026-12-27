//! Runtime content package root. Prompts and QQ copy land in a later change.

pub const package_name = "bot-content";

test "package root is named" {
    const std = @import("std");
    try std.testing.expectEqualStrings("bot-content", package_name);
}
