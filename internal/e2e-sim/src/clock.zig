//! Virtual clock for harness-local timeout arithmetic.
//!
//! The real `apps/qq-bot` runtime uses its own wall clock. This clock stays
//! available for mock-side deadline checks that must not wait on wall time.

const std = @import("std");

pub const action_timeout_ms: i64 = 60_000;
pub const dying_rescue_rounds: u8 = 1;

pub const Clock = struct {
    now_ms: i64 = 0,

    pub fn now(self: *const Clock) i64 {
        return self.now_ms;
    }

    pub fn advance(self: *Clock, delta_ms: i64) void {
        std.debug.assert(delta_ms >= 0);
        self.now_ms += delta_ms;
    }

    pub fn deadlineReached(self: *const Clock, deadline_ms: i64) bool {
        return self.now_ms >= deadline_ms;
    }
};

test "virtual clock advances without wall time" {
    var clock: Clock = .{};
    try std.testing.expectEqual(@as(i64, 0), clock.now());
    clock.advance(action_timeout_ms);
    try std.testing.expect(clock.deadlineReached(action_timeout_ms));
    try std.testing.expect(!clock.deadlineReached(action_timeout_ms + 1));
}
