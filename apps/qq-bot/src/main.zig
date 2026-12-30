//! QQ Bot application entry. WebSocket Gateway is the default transport.

const std = @import("std");
const config = @import("config.zig");
const app_mod = @import("app.zig");
pub const observe = @import("runtime/observe.zig");

pub const std_options: std.Options = .{
    .logFn = observe.logFn,
};

pub fn main(init: std.process.Init) !void {
    observe.bind(init.io, &.{});

    var loaded: ?config.Loaded = null;
    const run_result = run(init, &loaded);
    const shutdown_result = observe.shutdown();
    if (loaded) |*value| value.deinit();

    if (run_result) |_| {
        try shutdown_result;
    } else |err| {
        try shutdown_result;
        return err;
    }
}

fn run(init: std.process.Init, loaded_out: *?config.Loaded) !void {
    const io = init.io;
    loaded_out.* = config.load(io, init.gpa, init.environ_map) catch |err| {
        try observe.logError("startup failed", err);
        return err;
    };
    const loaded = &loaded_out.*.?;
    observe.bind(io, &.{
        loaded.secrets.app_secret,
        loaded.secrets.deepseek_api_key,
    });

    var runtime_app = app_mod.App.init(init.gpa, io, init.minimal.environ, loaded.runtime, loaded.secrets) catch |err| {
        try observe.logError("startup failed", err);
        return err;
    };
    const run_result = runtime_app.run();
    const deinit_result = runtime_app.deinit();
    if (run_result) |_| {
        deinit_result catch |err| {
            try observe.logError("startup failed", err);
            return err;
        };
    } else |run_err| {
        deinit_result catch |deinit_err| {
            try observe.logError("startup failed", deinit_err);
        };
        return run_err;
    }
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
    _ = observe;
    _ = @import("runtime/actor.zig");
    _ = @import("runtime/thinking.zig");
    _ = @import("trpg/decide.zig");
    _ = @import("trpg/tools.zig");
}

test "App.init failure shutdown reports drops before freeing bound secrets" {
    const io = std.testing.io;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    const secret = try arena.allocator().dupe(u8, "super-secret-value");

    observe.bind(io, &.{secret});
    observe.startCapture(std.testing.allocator);
    defer observe.stopCapture();
    observe.resetDropped();
    observe.failWrites(true);
    defer observe.failWrites(false);

    observe.logFn(.warn, .qq_api_gateway, "token {s}", .{secret});
    try std.testing.expectEqual(@as(u64, 1), observe.droppedCount());

    observe.failWrites(false);
    try observe.shutdown();
    arena.deinit();

    try std.testing.expect(std.mem.indexOf(u8, observe.captured(), "\"event\":\"dropped log lines: 1\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, observe.captured(), "super-secret-value") == null);
    try std.testing.expectEqual(@as(u64, 0), observe.droppedCount());
}

test "shutdown returns a failed dropped-line report" {
    const io = std.testing.io;
    observe.bind(io, &.{});
    observe.startCapture(std.testing.allocator);
    defer observe.stopCapture();
    observe.resetDropped();
    observe.failWrites(true);
    defer observe.failWrites(false);

    observe.logFn(.info, .qq_api_gateway, "hello", .{});
    try std.testing.expectEqual(@as(u64, 1), observe.droppedCount());
    try std.testing.expectError(error.WriteFailed, observe.shutdown());
    try std.testing.expectEqual(@as(u64, 1), observe.droppedCount());
    observe.resetDropped();
}
