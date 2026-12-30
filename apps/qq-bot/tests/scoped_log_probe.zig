//! Probe that `std.log.scoped` uses the application `std_options`.
//!
//! The default unit-test runner is the compilation root, so this executable
//! re-exports `qq_bot.std_options` and checks the captured line.

const std = @import("std");
const qq_bot = @import("qq_bot");
const observe = qq_bot.observe;

pub const std_options = qq_bot.std_options;

pub fn main() !void {
    var threaded: std.Io.Threaded = .init(std.heap.page_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    observe.bind(io, &.{"super-secret-value"});
    defer observe.unbind();
    observe.startCapture(std.heap.page_allocator);
    defer observe.stopCapture();

    std.log.scoped(.qq_api_gateway).info("auth {s}", .{"super-secret-value"});
    const line = std.mem.trim(u8, observe.captured(), "\n");
    if (!std.mem.startsWith(u8, line, "{")) return error.LogNotJson;
    if (std.mem.indexOf(u8, line, "\"level\":\"info\"") == null) return error.LogNotJson;
    if (std.mem.indexOf(u8, line, "\"scope\":\"qq_api_gateway\"") == null) return error.LogNotJson;
    if (std.mem.indexOf(u8, line, "super-secret-value") != null) return error.SecretLogged;
    if (std.mem.indexOf(u8, line, observe.redacted_label) == null) return error.SecretNotRedacted;
}
