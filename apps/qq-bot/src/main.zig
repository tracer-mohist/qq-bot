//! QQ Bot application entry. WebSocket Gateway is the default transport.

const std = @import("std");
const config = @import("config.zig");
const app_mod = @import("app.zig");

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    var loaded = config.load(io, init.gpa, init.environ_map) catch |err| {
        logFail(io, err);
        return err;
    };
    defer loaded.deinit();

    var runtime_app = try app_mod.App.init(init.gpa, io, init.minimal.environ, loaded.runtime, loaded.secrets);
    defer runtime_app.deinit();
    try runtime_app.run();
}

fn logFail(io: std.Io, err: anyerror) void {
    var buf: [256]u8 = undefined;
    var writer = std.Io.File.Writer.init(.stderr(), io, &buf);
    writer.interface.print("startup failed: {s}\n", .{@errorName(err)}) catch {};
    writer.interface.flush() catch {};
}

pub const ports = @import("ports.zig");
pub const router = @import("router.zig");
pub const session = @import("session.zig");
pub const live = @import("live.zig");
pub const app = @import("app.zig");
pub const aggregate = @import("trpg/aggregate.zig");
pub const clock = @import("runtime/clock.zig");
pub const timers = @import("runtime/timers.zig");
pub const trpg_mock = @import("trpg/engine.zig");
pub const deliberation = @import("runtime/deliberation.zig");

test {
    _ = @import("config.zig");
    _ = @import("ports.zig");
    _ = @import("session.zig");
    _ = @import("router.zig");
    _ = @import("live.zig");
    _ = @import("app.zig");
    _ = @import("trpg/engine.zig");
    _ = @import("trpg/aggregate.zig");
    _ = @import("trpg/history.zig");
    _ = @import("runtime/clock.zig");
    _ = @import("runtime/events.zig");
    _ = @import("runtime/outbox.zig");
    _ = @import("runtime/persist.zig");
    _ = @import("runtime/dedup.zig");
    _ = @import("runtime/log.zig");
    _ = @import("runtime/timers.zig");
    _ = @import("runtime/actor.zig");
    _ = @import("runtime/deliberation.zig");
    _ = @import("trpg/decide.zig");
    _ = @import("trpg/tool_tree.zig");
}
