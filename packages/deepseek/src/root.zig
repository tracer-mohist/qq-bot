//! DeepSeek client package root. Runtime request code lands in a later change.

pub const package_name = "deepseek";

test "package root is named" {
    const std = @import("std");
    try std.testing.expectEqualStrings("deepseek", package_name);
}
