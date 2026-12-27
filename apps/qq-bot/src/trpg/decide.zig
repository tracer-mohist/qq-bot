//! Decide/apply adapter over `packages/trpg-core`.
//!
//! Tool intents commit only through `Game.decide` then `Game.applyEvent`.
//! Dice and checks use the trpg-core parser, roller, and d100 polarity.

const std = @import("std");
const aggregate = @import("aggregate.zig");
const clock_mod = @import("../runtime/clock.zig");
const trpg_core = @import("trpg_core");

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

const host_skills = [_]trpg_core.character.SkillDef{.{ .name = "spot", .value = 40 }};
const host_def = trpg_core.CharacterDef{
    .id = "host",
    .name = "Host",
    .race = "human",
    .tier = 1,
    .attributes = .{ 40, 40, 40, 40, 40, 40 },
    .max_hp = 6,
    .max_san = 6,
    .max_luck = 4,
    .skills = &host_skills,
};
const catalog = trpg_core.Catalog{
    .characters = &.{host_def},
};

pub fn decide(
    game: ?*aggregate.Game,
    intent: Intent,
    clock: clock_mod.Clock,
    rng: *std.Random.DefaultPrng,
    action_char_limit: u32,
) Decision {
    _ = rng;
    return switch (intent) {
        .roll => |expr| rollIntent(expr, clock),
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

pub fn resolveCheck(target: i16, seed: u64) trpg_core.EventCheck {
    var rng = trpg_core.Rng.init(seed);
    const roll = rng.d100();
    const rolls = [_]u8{roll};
    return trpg_core.resolveEventRoll(&rolls, target, .normal, 0);
}

fn rollIntent(expr_raw: []const u8, clock: clock_mod.Clock) Decision {
    const expr = std.mem.trim(u8, expr_raw, " \t");
    const source = if (expr.len == 0) "1d20" else expr;
    _ = trpg_core.parseDice(source) catch return .{ .event = .{ .rejected = "invalid dice" } };

    var rules = trpg_core.Game.init(std.heap.page_allocator, catalog, 1);
    defer rules.deinit();
    var rules_rng = trpg_core.Rng.init(1);
    const core_clock = trpg_core.session.Clock{ .now_ms = @intCast(@max(clock.nowMs(), 0)) };
    advanceToPlay(&rules, core_clock, &rules_rng) catch {
        return .{ .event = .{ .rejected = "invalid dice" } };
    };

    const rolled = trpg_core.rollDice(&rules_rng, source) catch {
        return .{ .event = .{ .rejected = "invalid dice" } };
    };
    const decision = rules.decide(.{ .propose_tool_state = .{
        .name = "rules/dice",
        .payload = source,
    } }, core_clock, &rules_rng) catch {
        return .{ .event = .{ .rejected = "invalid dice" } };
    };
    defer trpg_core.session.freeResult(std.heap.page_allocator, decision);
    for (decision.events) |event| {
        rules.applyEvent(event) catch return .{ .event = .{ .rejected = "invalid dice" } };
    }
    const value: u32 = if (rolled.total < 0) 0 else @intCast(rolled.total);
    return .{ .event = .{ .rolled = .{ .expr = source, .value = value } } };
}

fn advanceToPlay(rules: *trpg_core.Game, clock: trpg_core.session.Clock, rng: *trpg_core.Rng) !void {
    trpg_core.session.freeResult(rules.allocator, try rules.transact(.begin_character_creation, clock, rng));
    trpg_core.session.freeResult(rules.allocator, try rules.transact(.{ .add_character = "host" }, clock, rng));
    trpg_core.session.freeResult(rules.allocator, try rules.transact(.begin_prologue, clock, rng));
    trpg_core.session.freeResult(rules.allocator, try rules.transact(.begin_action_collection, clock, rng));
}

test "decide records dice and rejects trailing garbage" {
    var rng = std.Random.DefaultPrng.init(1);
    var clock = clock_mod.ManualClock{};
    const ok = decide(null, .{ .roll = "1d20" }, clock.clock(), &rng, 80);
    try std.testing.expect(ok.event == .rolled);
    const bad = decide(null, .{ .roll = "1d20xyz" }, clock.clock(), &rng, 80);
    try std.testing.expect(bad.event == .rejected);
}

test "event check uses trpg-core d100 polarity" {
    const result = resolveCheck(100, 1);
    try std.testing.expect(result.success);
}
