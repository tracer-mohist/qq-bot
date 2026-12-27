//! Decide/apply adapter over `packages/trpg-core`.
//!
//! `/roll` commits only through the persisted `Game.decide` then
//! `Game.applyEvent` using `roll_dice`. The reply and `recorded_roll`
//! come from the applied `dice_rolled` event / `last_roll`.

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
pub const catalog = trpg_core.Catalog{
    .characters = &.{host_def},
};

pub fn initRules(allocator: std.mem.Allocator, seed: u64) trpg_core.Game {
    return trpg_core.Game.init(allocator, catalog, seed);
}

pub fn decide(
    store: *aggregate.Store,
    game: ?*aggregate.Game,
    intent: Intent,
    clock: clock_mod.Clock,
    rng: *std.Random.DefaultPrng,
    action_char_limit: u32,
) Decision {
    _ = rng;
    return switch (intent) {
        .roll => |expr| commitRoll(store, game, expr, clock),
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
        .rolled => |rolled| {
            const last = current.rules.last_roll orelse return;
            const committed = rollTotal(last.total);
            if (committed != rolled.value) return;
            if (!std.mem.eql(u8, current.rules.last_roll_expr, rolled.expr)) return;
            current.recorded_roll = committed;
        },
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

pub fn commitRoll(
    store: *aggregate.Store,
    game: ?*aggregate.Game,
    expr_raw: []const u8,
    clock: clock_mod.Clock,
) Decision {
    const expr = std.mem.trim(u8, expr_raw, " \t");
    const source = if (expr.len == 0) "1d20" else expr;
    _ = trpg_core.parseDice(source) catch return .{ .event = .{ .rejected = "invalid dice" } };

    const rules = rulesFor(store, game);
    ensurePlayable(rules, clock) catch return .{ .event = .{ .rejected = "invalid dice" } };

    const decision = rules.decide(.{ .roll_dice = source }, coreClock(clock), &rules.rng) catch {
        return .{ .event = .{ .rejected = "invalid dice" } };
    };
    defer trpg_core.session.freeResult(rules.allocator, decision);
    if (decision.events.len == 0 or decision.events[0].body != .dice_rolled) {
        return .{ .event = .{ .rejected = "invalid dice" } };
    }
    rules.applyEvents(decision.events) catch return .{ .event = .{ .rejected = "invalid dice" } };

    const applied = appliedRoll(rules) orelse return .{ .event = .{ .rejected = "invalid dice" } };
    return .{ .event = .{ .rolled = .{ .expr = applied.expr, .value = applied.value } } };
}

pub fn commitRound(store: *aggregate.Store, game: *aggregate.Game, clock: clock_mod.Clock) !u32 {
    const rules = &game.rules;
    try ensureResolution(rules, clock);

    const checked = try rules.transact(.{ .resolve_check = .{
        .actor_id = "host",
        .target = 50,
    } }, coreClock(clock), &rules.rng);
    defer trpg_core.session.freeResult(rules.allocator, checked);
    if (checked.events.len == 0 or checked.events[0].body != .check_resolved) return error.InvalidToolProposal;
    const kept = checked.events[0].body.check_resolved.result.kept;

    const payload = try std.fmt.allocPrint(store.allocator, "1d100={d}", .{kept});
    defer store.allocator.free(payload);
    const proposed = try rules.transact(.{ .propose_tool_state = .{
        .name = "rules/check",
        .payload = payload,
    } }, coreClock(clock), &rules.rng);
    defer trpg_core.session.freeResult(rules.allocator, proposed);

    const applied = parseAppliedRoll(rules.last_tool_payload) orelse return error.InvalidToolProposal;
    if (applied != kept) return error.InvalidToolProposal;
    game.recorded_roll = applied;
    return applied;
}

pub fn restoreRules(
    rules: *trpg_core.Game,
    phase_name: []const u8,
    rng_state: trpg_core.RngState,
    tool_name: []const u8,
    tool_payload: []const u8,
    roll_expr: []const u8,
    roll_total: ?i32,
) !void {
    const clock = clock_mod.Clock{ .ptr = undefined, .nowFn = zeroNow };
    try ensurePlayable(rules, clock);
    const phase = std.meta.stringToEnum(trpg_core.Phase, phase_name) orelse .action_collection;
    if (phase == .resolution or phase == .narration or phase == .ending) {
        try ensureResolution(rules, clock);
    }
    if (phase == .narration) {
        try transact(rules, .finish_resolution, clock);
    }
    rules.restoreRng(rng_state);
    if (tool_name.len > 0 and tool_payload.len > 0) {
        try rules.applyEvent(.{
            .at_ms = 0,
            .body = .{ .tool_state_committed = .{ .name = tool_name, .payload = tool_payload } },
        });
    }
    if (roll_expr.len > 0) {
        if (roll_total) |total| {
            var result = std.mem.zeroes(trpg_core.Roll);
            result.total = total;
            try rules.applyEvent(.{
                .at_ms = 0,
                .body = .{ .dice_rolled = .{
                    .expr = roll_expr,
                    .result = result,
                    .rng_after = rng_state,
                } },
            });
        }
    }
}

pub fn prepareRules(rules: *trpg_core.Game, clock: clock_mod.Clock) !void {
    try ensurePlayable(rules, clock);
}

fn rulesFor(store: *aggregate.Store, game: ?*aggregate.Game) *trpg_core.Game {
    if (game) |current| return &current.rules;
    return &store.table_rules;
}

fn ensurePlayable(rules: *trpg_core.Game, clock: clock_mod.Clock) !void {
    if (rules.phase == .ending) return error.WrongPhase;
    if (rules.phase != .lobby) return;
    try transact(rules, .begin_character_creation, clock);
    try transact(rules, .{ .add_character = "host" }, clock);
    try transact(rules, .begin_prologue, clock);
    try transact(rules, .begin_action_collection, clock);
}

fn ensureResolution(rules: *trpg_core.Game, clock: clock_mod.Clock) !void {
    try ensurePlayable(rules, clock);
    if (rules.phase == .prologue) try transact(rules, .begin_action_collection, clock);
    if (rules.phase == .narration) try transact(rules, .finish_narration, clock);
    if (rules.phase == .action_collection) try transact(rules, .begin_resolution, clock);
    if (rules.phase != .resolution) return error.WrongPhase;
}

fn transact(rules: *trpg_core.Game, command: trpg_core.Command, clock: clock_mod.Clock) !void {
    const decision = try rules.transact(command, coreClock(clock), &rules.rng);
    trpg_core.session.freeResult(rules.allocator, decision);
}

fn coreClock(clock: clock_mod.Clock) trpg_core.session.Clock {
    return .{ .now_ms = @intCast(@max(clock.nowMs(), 0)) };
}

fn zeroNow(_: *anyopaque) i64 {
    return 0;
}

fn appliedRoll(rules: *const trpg_core.Game) ?struct { expr: []const u8, value: u32 } {
    const last = rules.last_roll orelse return null;
    if (rules.last_roll_expr.len == 0) return null;
    return .{ .expr = rules.last_roll_expr, .value = rollTotal(last.total) };
}

fn rollTotal(total: i32) u32 {
    return if (total < 0) 0 else @intCast(total);
}

fn parseAppliedRoll(payload: []const u8) ?u32 {
    const eq = std.mem.lastIndexOfScalar(u8, payload, '=') orelse return null;
    return std.fmt.parseInt(u32, payload[eq + 1 ..], 10) catch null;
}

test "decide records dice and rejects trailing garbage" {
    var store = aggregate.Store.init(std.testing.allocator, 1, 60_000, 80);
    defer store.deinit();
    var rng = std.Random.DefaultPrng.init(1);
    var clock = clock_mod.ManualClock{};
    const ok = decide(&store, null, .{ .roll = "1d20" }, clock.clock(), &rng, 80);
    try std.testing.expect(ok.event == .rolled);
    try std.testing.expectEqualStrings("1d20", store.table_rules.last_roll_expr);
    try std.testing.expect(store.table_rules.last_roll != null);
    const before_phase = store.table_rules.phase;
    const before_rng = store.table_rules.rngState();
    const before_total = store.table_rules.last_roll.?.total;
    const bad = decide(&store, null, .{ .roll = "1d20xyz" }, clock.clock(), &rng, 80);
    try std.testing.expect(bad.event == .rejected);
    try std.testing.expect(store.table_rules.phase == before_phase);
    try std.testing.expectEqual(before_rng.s, store.table_rules.rngState().s);
    try std.testing.expectEqual(before_total, store.table_rules.last_roll.?.total);
}

test "roll reply and recorded_roll come from the persisted applied event" {
    var store = aggregate.Store.init(std.testing.allocator, 1, 60_000, 80);
    defer store.deinit();
    const game = try store.start("group:g1", "lantern", "host", "gate");
    var clock = clock_mod.ManualClock{};
    try prepareRules(&game.rules, clock.clock());
    var preview = game.rules.rng;
    const decided = try game.rules.decide(.{ .roll_dice = "1d20" }, .{ .now_ms = 0 }, &preview);
    defer trpg_core.session.freeResult(game.rules.allocator, decided);
    try std.testing.expect(decided.events[0].body == .dice_rolled);
    const expected = decided.events[0].body.dice_rolled;
    const decision = commitRoll(&store, game, "1d20", clock.clock());
    try std.testing.expect(decision.event == .rolled);
    try std.testing.expectEqualStrings("1d20", game.rules.last_roll_expr);
    try std.testing.expectEqual(expected.result.total, game.rules.last_roll.?.total);
    try std.testing.expectEqual(rollTotal(expected.result.total), decision.event.rolled.value);
    try std.testing.expectEqual(expected.rng_after.s, game.rules.rngState().s);
    apply(game, decision.event);
    try std.testing.expectEqual(rollTotal(expected.result.total), game.recorded_roll);
}

test "recorded_roll stays unset when persisted apply is skipped" {
    var store = aggregate.Store.init(std.testing.allocator, 1, 60_000, 80);
    defer store.deinit();
    const game = try store.start("group:g1", "lantern", "host", "gate");
    apply(game, .{ .rolled = .{ .expr = "1d20", .value = 16 } });
    try std.testing.expectEqual(@as(u32, 0), game.recorded_roll);
    try std.testing.expectEqualStrings("", game.rules.last_roll_expr);
    try std.testing.expect(game.rules.last_roll == null);
}

test "trailing garbage rejects and changes nothing" {
    var store = aggregate.Store.init(std.testing.allocator, 1, 60_000, 80);
    defer store.deinit();
    const game = try store.start("group:g1", "lantern", "host", "gate");
    var clock = clock_mod.ManualClock{};
    try prepareRules(&game.rules, clock.clock());
    const phase = game.rules.phase;
    const rng_state = game.rules.rngState();
    const decision = commitRoll(&store, game, "1d20xyz", clock.clock());
    try std.testing.expect(decision.event == .rejected);
    try std.testing.expect(game.rules.phase == phase);
    try std.testing.expectEqual(rng_state.s, game.rules.rngState().s);
    try std.testing.expectEqualStrings("", game.rules.last_roll_expr);
    try std.testing.expect(game.rules.last_roll == null);
    try std.testing.expectEqual(@as(u32, 0), game.recorded_roll);
}

test "event check uses trpg-core d100 polarity" {
    const result = resolveCheck(100, 1);
    try std.testing.expect(result.success);
}
