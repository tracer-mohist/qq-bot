//! Local decide/apply adapter for the intended `packages/trpg-core` surface.
//!
//! Tool intents commit only through decide then apply. Dice live in events.

const std = @import("std");
const aggregate = @import("aggregate.zig");
const clock_mod = @import("../runtime/clock.zig");

pub const Intent = union(enum) {
    roll: []const u8,
    submit_action: struct { player_id: []const u8, text: []const u8 },
};

pub const Event = union(enum) {
    rolled: struct { expr: []const u8, value: u32 },
    action_accepted: void,
    rejected: []const u8,
};

pub const Decision = struct {
    event: Event,
};

pub fn decide(
    game: ?*aggregate.Game,
    intent: Intent,
    clock: clock_mod.Clock,
    rng: *std.Random.DefaultPrng,
    action_char_limit: u32,
) Decision {
    _ = clock;
    return switch (intent) {
        .roll => |expr| blk: {
            if (!validDice(expr)) break :blk .{ .event = .{ .rejected = "invalid dice" } };
            const sides = diceSides(expr);
            const value: u32 = @intCast(1 + (rng.next() % sides));
            break :blk .{ .event = .{ .rolled = .{ .expr = expr, .value = value } } };
        },
        .submit_action => |action| blk: {
            const current = game orelse break :blk .{ .event = .{ .rejected = "no game" } };
            if (current.paused or current.phase != .action_collection or current.committed) {
                break :blk .{ .event = .{ .rejected = "not collecting" } };
            }
            if (action.text.len > action_char_limit) break :blk .{ .event = .{ .rejected = "too long" } };
            break :blk .{ .event = .{ .action_accepted = {} } };
        },
    };
}

pub fn apply(game: ?*aggregate.Game, event: Event) void {
    const current = game orelse return;
    switch (event) {
        .rolled => |rolled| current.recorded_roll = rolled.value,
        .action_accepted => {},
        .rejected => {},
    }
}

fn validDice(expr_raw: []const u8) bool {
    const expr = std.mem.trim(u8, expr_raw, " \t");
    if (expr.len == 0) return true;
    const d_index = std.mem.indexOfScalar(u8, expr, 'd') orelse std.mem.indexOfScalar(u8, expr, 'D') orelse return false;
    const rest = expr[d_index + 1 ..];
    if (rest.len == 0) return false;
    for (rest) |c| if (!std.ascii.isDigit(c)) return false;
    if (d_index > 0) {
        for (expr[0..d_index]) |c| if (!std.ascii.isDigit(c)) return false;
    }
    return true;
}

fn diceSides(expr_raw: []const u8) u32 {
    const expr = std.mem.trim(u8, expr_raw, " \t");
    if (expr.len == 0) return 20;
    const d_index = std.mem.indexOfScalar(u8, expr, 'd') orelse std.mem.indexOfScalar(u8, expr, 'D') orelse return 20;
    return std.fmt.parseInt(u32, expr[d_index + 1 ..], 10) catch 20;
}

test "decide records dice and rejects trailing garbage" {
    var rng = std.Random.DefaultPrng.init(1);
    var clock = clock_mod.ManualClock{};
    const ok = decide(null, .{ .roll = "1d20" }, clock.clock(), &rng, 80);
    try std.testing.expect(ok.event == .rolled);
    const bad = decide(null, .{ .roll = "1d20xyz" }, clock.clock(), &rng, 80);
    try std.testing.expect(bad.event == .rejected);
}
