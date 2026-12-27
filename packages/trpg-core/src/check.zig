//! Unified d100 checks.
//!
//! Event checks succeed when `d100 <= target`. Advantage keeps the lower die.
//! Disadvantage keeps the higher die. If both flags are set they cancel.
//! Growth checks succeed strictly when `roll > current`.
//! Pressure subtracts a fixed penalty for each elapsed round.

const std = @import("std");
const rng_mod = @import("rng.zig");

pub const pressure_per_round: i16 = 2;

pub const Mode = enum {
    normal,
    advantage,
    disadvantage,
};

pub const EventResult = struct {
    rolls: [2]u8,
    roll_count: u8,
    kept: u8,
    target: i16,
    effective_target: i16,
    success: bool,
    mode: Mode,
};

pub const GrowthResult = struct {
    roll: u8,
    current: u8,
    success: bool,
};

pub fn cancelMode(advantage: bool, disadvantage: bool) Mode {
    if (advantage == disadvantage) return .normal;
    return if (advantage) .advantage else .disadvantage;
}

pub fn applyPressure(target: i16, elapsed_rounds: u16) i16 {
    const penalty = pressure_per_round * @as(i16, @intCast(@min(elapsed_rounds, 1000)));
    return target - penalty;
}

pub fn resolveEventRoll(rolls: []const u8, target: i16, mode: Mode, elapsed_rounds: u16) EventResult {
    std.debug.assert(rolls.len >= 1);
    const effective = applyPressure(target, elapsed_rounds);
    var kept = rolls[0];
    var count: u8 = 1;
    var stored = [2]u8{ rolls[0], 0 };
    if (mode != .normal) {
        std.debug.assert(rolls.len >= 2);
        stored[1] = rolls[1];
        count = 2;
        kept = switch (mode) {
            .advantage => @min(rolls[0], rolls[1]),
            .disadvantage => @max(rolls[0], rolls[1]),
            .normal => rolls[0],
        };
    }
    return .{
        .rolls = stored,
        .roll_count = count,
        .kept = kept,
        .target = target,
        .effective_target = effective,
        .success = @as(i16, kept) <= effective,
        .mode = mode,
    };
}

pub fn event(
    rng: *rng_mod.Rng,
    target: i16,
    mode: Mode,
    elapsed_rounds: u16,
) EventResult {
    var rolls = [2]u8{ rng.d100(), 0 };
    if (mode != .normal) rolls[1] = rng.d100();
    const slice: []const u8 = if (mode == .normal) rolls[0..1] else rolls[0..2];
    return resolveEventRoll(slice, target, mode, elapsed_rounds);
}

pub fn resolveGrowthRoll(roll: u8, current: u8) GrowthResult {
    return .{
        .roll = roll,
        .current = current,
        .success = roll > current,
    };
}

pub fn growth(rng: *rng_mod.Rng, current: u8) GrowthResult {
    return resolveGrowthRoll(rng.d100(), current);
}

test "event success is inclusive at the target" {
    const hit = resolveEventRoll(&.{50}, 50, .normal, 0);
    try std.testing.expect(hit.success);
    const miss = resolveEventRoll(&.{51}, 50, .normal, 0);
    try std.testing.expect(!miss.success);
}

test "advantage keeps the lower die and disadvantage keeps the higher die" {
    const adv = resolveEventRoll(&.{ 80, 20 }, 50, .advantage, 0);
    try std.testing.expectEqual(@as(u8, 20), adv.kept);
    try std.testing.expect(adv.success);

    const dis = resolveEventRoll(&.{ 80, 20 }, 50, .disadvantage, 0);
    try std.testing.expectEqual(@as(u8, 80), dis.kept);
    try std.testing.expect(!dis.success);
}

test "growth requires a strict greater-than roll" {
    try std.testing.expect(!resolveGrowthRoll(40, 40).success);
    try std.testing.expect(resolveGrowthRoll(41, 40).success);
}

test "pressure applies a fixed penalty per elapsed round" {
    try std.testing.expectEqual(@as(i16, 46), applyPressure(50, 2));
    const pressed = resolveEventRoll(&.{47}, 50, .normal, 2);
    try std.testing.expect(!pressed.success);
}

test "advantage and disadvantage cancel" {
    try std.testing.expectEqual(Mode.normal, cancelMode(true, true));
    try std.testing.expectEqual(Mode.advantage, cancelMode(true, false));
    try std.testing.expectEqual(Mode.disadvantage, cancelMode(false, true));
}

test "live event rolls stay deterministic for a seed" {
    var a = rng_mod.Rng.init(2026);
    var b = rng_mod.Rng.init(2026);
    const left = event(&a, 55, .advantage, 1);
    const right = event(&b, 55, .advantage, 1);
    try std.testing.expectEqual(left.kept, right.kept);
    try std.testing.expectEqual(left.success, right.success);
    try std.testing.expectEqual(@min(left.rolls[0], left.rolls[1]), left.kept);
}
