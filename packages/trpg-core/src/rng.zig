//! Seeded xoshiro256++ PRNG for deterministic replay.
//!
//! The same seed and the same call sequence always produce the same faces.
//! Persist `State` with the rest of a session so a restart never rerolls.

const std = @import("std");

pub const State = struct {
    s: [4]u64,
};

pub const Error = error{
    InvalidSides,
};

pub const Rng = struct {
    prng: std.Random.Xoshiro256,

    pub fn init(seed: u64) Rng {
        return .{ .prng = std.Random.Xoshiro256.init(seed) };
    }

    pub fn save(self: Rng) State {
        return .{ .s = self.prng.s };
    }

    pub fn restore(state: State) Rng {
        return .{ .prng = .{ .s = state.s } };
    }

    /// Uniform integer in `1..=sides`.
    pub fn die(self: *Rng, sides: u16) Error!u16 {
        if (sides == 0) return error.InvalidSides;
        var random = self.prng.random();
        return random.intRangeAtMost(u16, 1, sides);
    }

    pub fn d100(self: *Rng) u8 {
        return @intCast(self.die(100) catch unreachable);
    }
};

test "same seed replays the same sequence" {
    var a = Rng.init(0xC0FFEE);
    var b = Rng.init(0xC0FFEE);
    var i: usize = 0;
    while (i < 32) : (i += 1) {
        try std.testing.expectEqual(try a.die(20), try b.die(20));
    }
}

test "different seeds diverge" {
    var a = Rng.init(1);
    var b = Rng.init(2);
    var same = true;
    var i: usize = 0;
    while (i < 16) : (i += 1) {
        if (try a.die(100) != try b.die(100)) same = false;
    }
    try std.testing.expect(!same);
}

test "die stays inside 1 through sides" {
    var rng = Rng.init(7);
    var i: usize = 0;
    while (i < 200) : (i += 1) {
        const face = try rng.die(6);
        try std.testing.expect(face >= 1 and face <= 6);
    }
    try std.testing.expectEqual(@as(u16, 1), try rng.die(1));
    try std.testing.expectError(error.InvalidSides, rng.die(0));
}

test "saved state restores the remaining sequence" {
    var rng = Rng.init(99);
    _ = try rng.die(20);
    const snap = rng.save();
    const first = try rng.die(12);
    const second = try rng.die(12);
    var restored = Rng.restore(snap);
    try std.testing.expectEqual(first, try restored.die(12));
    try std.testing.expectEqual(second, try restored.die(12));
}
