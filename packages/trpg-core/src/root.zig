//! Deterministic TRPG rules engine.
//!
//! This package depends only on the Zig standard library. It owns dice,
//! attributes, unified effects, checks, conditions, items, tasks, crises,
//! and turn state. It does not import qq-api, deepseek, bot-content,
//! narrative-engine, scenario-pack, apps/qq-bot, or internal modules.
//!
//! Event checks succeed when d100 <= target. Advantage keeps the lower die.
//! Disadvantage keeps the higher die. Growth checks succeed when roll > current.

const std = @import("std");

pub const rng = @import("rng.zig");
pub const dice = @import("dice.zig");
pub const effect = @import("effect.zig");
pub const item = @import("item.zig");
pub const character = @import("character.zig");
pub const check = @import("check.zig");
pub const session = @import("session.zig");
pub const history = @import("history");

pub const Rng = rng.Rng;
pub const RngState = rng.State;
pub const Expr = dice.Expr;
pub const Roll = dice.Roll;
pub const Attr = character.Attr;
pub const CharacterDef = character.Definition;
pub const Character = character.Instance;
pub const EffectDef = effect.Definition;
pub const ItemDef = item.Definition;
pub const CheckMode = check.Mode;
pub const EventCheck = check.EventResult;
pub const GrowthCheck = check.GrowthResult;
pub const Phase = session.Phase;
pub const Command = session.Command;
pub const Event = session.Event;
pub const Game = session.Game;
pub const Catalog = session.Catalog;
pub const HistoryTree = history.Tree;
pub const Visibility = history.Visibility;
pub const decide = Game.decide;
pub const applyEvent = Game.applyEvent;
pub const replayEvents = Game.replay;

pub const parseDice = dice.parse;
pub const rollDice = dice.rollExpr;
pub const formatDice = dice.format;
pub const resolveEventRoll = check.resolveEventRoll;
pub const resolveGrowthRoll = check.resolveGrowthRoll;

const dice_fixture_zon = @embedFile("fixtures/dice.zon");
const check_fixture_zon = @embedFile("fixtures/checks.zon");
const session_fixture_zon = @embedFile("fixtures/session.zon");

const DiceFixture = struct {
    parse_ok: []const []const u8,
    parse_err: []const []const u8,
};

const CheckFixture = struct {
    events: []const EventCase,
    growth: []const GrowthCase,
    advantage: []const ModeCase,
    disadvantage: []const ModeCase,
};

const EventCase = struct {
    roll: u8,
    target: i16,
    elapsed_rounds: u16 = 0,
    success: bool,
};

const GrowthCase = struct {
    roll: u8,
    current: u8,
    success: bool,
};

const ModeCase = struct {
    a: u8,
    b: u8,
    target: i16,
    kept: u8,
    success: bool,
};

const SessionFixture = struct {
    seed: u64,
    actor_id: []const u8,
    action: []const u8,
    crisis: []const u8,
    check_target: i16,
};

fn parseFixture(comptime T: type, arena: std.mem.Allocator, source: [:0]const u8) !T {
    var diagnostics: std.zon.parse.Diagnostics = undefined;
    return std.zon.parse.fromSlice(T, .{
        .gpa = std.testing.allocator,
        .arena = arena,
        .source = source,
        .diagnostics = &diagnostics,
    }) catch |err| switch (err) {
        error.OutOfMemory => return err,
        error.ParseZon => {
            diagnostics.log("fixture");
            return err;
        },
    };
}

test {
    std.testing.refAllDecls(@This());
    _ = rng;
    _ = dice;
    _ = effect;
    _ = item;
    _ = character;
    _ = check;
    _ = session;
    _ = history;
}

test "dice fixtures parse or fail strictly" {
    var arena_allocator = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_allocator.deinit();
    const fixture = try parseFixture(DiceFixture, arena_allocator.allocator(), dice_fixture_zon);
    for (fixture.parse_ok) |expr| {
        _ = dice.parse(expr) catch |err| {
            std.debug.print("expected parse success for {s}: {s}\n", .{ expr, @errorName(err) });
            return err;
        };
    }
    for (fixture.parse_err) |expr| {
        if (dice.parse(expr)) |_| {
            std.debug.print("expected parse failure for {s}\n", .{expr});
            return error.TestUnexpectedSuccess;
        } else |_| {}
    }
}

test "check fixtures lock d100 polarity and growth" {
    var arena_allocator = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_allocator.deinit();
    const fixture = try parseFixture(CheckFixture, arena_allocator.allocator(), check_fixture_zon);
    for (fixture.events) |case| {
        const rolls = [_]u8{case.roll};
        const result = check.resolveEventRoll(&rolls, case.target, .normal, case.elapsed_rounds);
        try std.testing.expectEqual(case.success, result.success);
    }
    for (fixture.growth) |case| {
        try std.testing.expectEqual(case.success, check.resolveGrowthRoll(case.roll, case.current).success);
    }
    for (fixture.advantage) |case| {
        const rolls = [_]u8{ case.a, case.b };
        const result = check.resolveEventRoll(&rolls, case.target, .advantage, 0);
        try std.testing.expectEqual(case.kept, result.kept);
        try std.testing.expectEqual(@min(case.a, case.b), result.kept);
        try std.testing.expectEqual(case.success, result.success);
    }
    for (fixture.disadvantage) |case| {
        const rolls = [_]u8{ case.a, case.b };
        const result = check.resolveEventRoll(&rolls, case.target, .disadvantage, 0);
        try std.testing.expectEqual(case.kept, result.kept);
        try std.testing.expectEqual(@max(case.a, case.b), result.kept);
        try std.testing.expectEqual(case.success, result.success);
    }
}

test "session fixture runs a deterministic round" {
    var arena_allocator = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_allocator.deinit();
    const fixture = try parseFixture(SessionFixture, arena_allocator.allocator(), session_fixture_zon);
    const allocator = std.testing.allocator;
    const skills = [_]character.SkillDef{.{ .name = "spot", .value = 40 }};
    const catalog = Catalog{
        .characters = &.{
            .{
                .id = fixture.actor_id,
                .name = "Fixture",
                .race = "human",
                .tier = 1,
                .attributes = .{ 40, 40, 40, 40, 40, 40 },
                .max_hp = 6,
                .max_san = 6,
                .max_luck = 4,
                .skills = &skills,
            },
        },
    };

    const clock = session.Clock{ .now_ms = 5_000 };
    var game = Game.init(allocator, catalog, fixture.seed);
    defer game.deinit();
    session.freeResult(allocator, try game.transact(.begin_character_creation, clock, &game.rng));
    session.freeResult(allocator, try game.transact(.{ .add_character = fixture.actor_id }, clock, &game.rng));
    session.freeResult(allocator, try game.transact(.begin_prologue, clock, &game.rng));
    session.freeResult(allocator, try game.transact(.begin_action_collection, clock, &game.rng));
    session.freeResult(allocator, try game.transact(.{ .submit_action = .{
        .actor_id = fixture.actor_id,
        .text = fixture.action,
    } }, clock, &game.rng));
    session.freeResult(allocator, try game.transact(.{ .declare_crisis = fixture.crisis }, clock, &game.rng));
    session.freeResult(allocator, try game.transact(.begin_resolution, clock, &game.rng));
    const checked = try game.transact(.{ .resolve_check = .{
        .actor_id = fixture.actor_id,
        .target = fixture.check_target,
        .advantage = true,
    } }, clock, &game.rng);
    defer session.freeResult(allocator, checked);
    try std.testing.expect(checked.events[0].body == .check_resolved);
    try std.testing.expectEqual(clock.now_ms, checked.events[0].at_ms);
    try std.testing.expectEqual(
        @min(checked.events[0].body.check_resolved.result.rolls[0], checked.events[0].body.check_resolved.result.rolls[1]),
        checked.events[0].body.check_resolved.result.kept,
    );
    var replay = Game.init(allocator, catalog, fixture.seed);
    defer replay.deinit();
    session.freeResult(allocator, try replay.transact(.begin_character_creation, clock, &replay.rng));
    session.freeResult(allocator, try replay.transact(.{ .add_character = fixture.actor_id }, clock, &replay.rng));
    session.freeResult(allocator, try replay.transact(.begin_prologue, clock, &replay.rng));
    session.freeResult(allocator, try replay.transact(.begin_action_collection, clock, &replay.rng));
    session.freeResult(allocator, try replay.transact(.{ .submit_action = .{
        .actor_id = fixture.actor_id,
        .text = fixture.action,
    } }, clock, &replay.rng));
    session.freeResult(allocator, try replay.transact(.{ .declare_crisis = fixture.crisis }, clock, &replay.rng));
    session.freeResult(allocator, try replay.transact(.begin_resolution, clock, &replay.rng));
    const replay_rng = replay.rngState();
    try replay.replay(checked.events);
    try std.testing.expectEqual(game.phase, replay.phase);
    try std.testing.expectEqual(game.actors[0].hp, replay.actors[0].hp);
    try std.testing.expectEqual(replay_rng.s, replay.rngState().s);

    session.freeResult(allocator, try game.transact(.finish_resolution, clock, &game.rng));
    try std.testing.expectEqual(Phase.narration, game.phase);
}
