//! QQ Bot application entry. WebSocket Gateway is the default transport.

const std = @import("std");
const config = @import("config.zig");
const app_mod = @import("app.zig");

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    var loaded = config.load(io, init.gpa, init.environ_map) catch |err| {
        try logFail(io, err);
        return err;
    };
    defer loaded.deinit();

    var runtime_app = try app_mod.App.init(init.gpa, io, init.minimal.environ, loaded.runtime, loaded.secrets);
    const run_result = runtime_app.run();
    const deinit_result = runtime_app.deinit();
    if (run_result) |_| {
        deinit_result catch |err| {
            try logFail(io, err);
            return err;
        };
    } else |run_err| {
        deinit_result catch |deinit_err| {
            try logFail(io, deinit_err);
        };
        return run_err;
    }
}

fn logFail(io: std.Io, err: anyerror) !void {
    var buf: [256]u8 = undefined;
    var writer = std.Io.File.Writer.init(.stderr(), io, &buf);
    try writer.interface.print("startup failed: {s}\n", .{@errorName(err)});
    try writer.interface.flush();
}

pub const ports = @import("ports.zig");
pub const router = @import("router.zig");
pub const session = @import("session.zig");
pub const live = @import("live.zig");
pub const app = @import("app.zig");
pub const aggregate = @import("trpg/aggregate.zig");
pub const clock = @import("runtime/clock.zig");
pub const trpg_live = @import("trpg/engine.zig");
pub const deliberation = @import("runtime/thinking.zig");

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
    _ = @import("runtime/actor.zig");
    _ = @import("runtime/thinking.zig");
    _ = @import("trpg/decide.zig");
    _ = @import("trpg/tools.zig");
}
