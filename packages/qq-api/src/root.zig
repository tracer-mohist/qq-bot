//! QQ Bot API client package root. Runtime protocol code lands in a later change.

pub const package_name = "qq-api";

test "package root is named" {
    const std = @import("std");
    try std.testing.expectEqualStrings("qq-api", package_name);
}
