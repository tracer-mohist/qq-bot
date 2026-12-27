//! Clock abstraction so action timeouts can be tested with a virtual clock.

const std = @import("std");

pub const Clock = struct {
    ptr: *anyopaque,
    nowFn: *const fn (ptr: *anyopaque) i64,

    pub fn nowMs(self: Clock) i64 {
        return self.nowFn(self.ptr);
    }
};

pub const ManualClock = struct {
    now_ms: i64 = 0,

    pub fn clock(self: *ManualClock) Clock {
        return .{ .ptr = self, .nowFn = nowMs };
    }

    fn nowMs(ptr: *anyopaque) i64 {
        const self: *ManualClock = @ptrCast(@alignCast(ptr));
        return self.now_ms;
    }

    pub fn advance(self: *ManualClock, delta_ms: i64) void {
        self.now_ms += delta_ms;
    }
};

pub const RealClock = struct {
    io: std.Io,

    pub fn clock(self: *RealClock) Clock {
        return .{ .ptr = self, .nowFn = nowMs };
    }

    fn nowMs(ptr: *anyopaque) i64 {
        const self: *RealClock = @ptrCast(@alignCast(ptr));
        return std.Io.Timestamp.now(self.io, .real).toMilliseconds();
    }
};

test "manual clock advances" {
    var manual = ManualClock{};
    manual.advance(60_000);
    try std.testing.expectEqual(@as(i64, 60_000), manual.clock().nowMs());
}
