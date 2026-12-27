//! Decide/apply adapter over `packages/trpg-core`.
//!
//! `/roll` commits only through the persisted `Game.decide` then
//! `Game.applyEvent` using `roll_dice`. The reply and `recorded_roll`
//! come from the applied `dice_rolled` event / `last_roll`.

const std = @import("std");
const aggregate = @import("aggregate.zig");
const clock_mod = @import("../runtime/clock.zig");
const engine = @import("engine.zig");
const trpg_core = @import("trpg_core");
const scenario_pack = @import("scenario_pack");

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

const player_skills = [_]trpg_core.character.SkillDef{.{ .name = "spot", .value = 40 }};
const host_def = trpg_core.CharacterDef{
    .id = "host",
    .name = "Host",
    .race = "human",
    .tier = 1,
    .attributes = .{ 40, 40, 40, 40, 40, 40 },
    .max_hp = 6,
    .max_san = 6,
    .max_luck = 4,
    .skills = &player_skills,
};
pub const catalog = trpg_core.Catalog{
    .characters = &.{host_def},
};

pub fn initRules(allocator: std.mem.Allocator, seed: u64) trpg_core.Game {
    return trpg_core.Game.init(allocator, .{}, seed);
}

pub fn initTableRules(allocator: std.mem.Allocator, seed: u64) trpg_core.Game {
    return trpg_core.Game.init(allocator, catalog, seed);
}

pub fn characterIdOk(id: []const u8) bool {
    return id.len > 0 and id.len <= trpg_core.character.max_name_len;
}

pub fn bindCatalog(game: *aggregate.Game) error{ CharacterCapacity, InvalidCharacterId }!void {
    if (game.players.items.len > trpg_core.session.max_characters) return error.CharacterCapacity;
    game.rule_def_len = 0;
    for (game.players.items) |player| {
        if (!characterIdOk(player.id)) return error.InvalidCharacterId;
        game.rule_defs[game.rule_def_len] = .{
            .id = player.id,
            .name = player.id,
            .race = "human",
            .tier = 1,
            .attributes = .{ 40, 40, 40, 40, 40, 40 },
            .max_hp = 6,
            .max_san = 6,
            .max_luck = 4,
            .skills = &player_skills,
        };
        game.rule_def_len += 1;
    }
    game.rules.catalog.characters = game.rule_defs[0..game.rule_def_len];
}

pub fn decide(
    store: *aggregate.Store,
    game: ?*aggregate.Game,
    intent: Intent,
    clock: clock_mod.Clock,
    action_char_limit: u32,
) !Decision {
    return switch (intent) {
        .roll => |expr| try commitRoll(store, game, expr, clock),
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

pub fn commitRoll(
    store: *aggregate.Store,
    game: ?*aggregate.Game,
    expr_raw: []const u8,
    clock: clock_mod.Clock,
) !Decision {
    const expr = std.mem.trim(u8, expr_raw, " \t");
    const source = if (expr.len == 0) "1d20" else expr;
    _ = trpg_core.parseDice(source) catch return .{ .event = .{ .rejected = "invalid dice" } };

    if (game) |current| {
        try prepareGame(current, clock);
    }
    defer if (game) |current| releaseRetiredRules(current);
    const rules = rulesFor(store, game);
    if (game == null) {
        try ensurePlayable(rules, clock, &.{});
    }

    const decision = try rules.decide(.{ .roll_dice = source }, coreClock(clock), &rules.rng);
    defer trpg_core.session.freeResult(rules.allocator, decision);
    if (decision.events.len == 0 or decision.events[0].body != .dice_rolled) {
        return error.InvalidToolProposal;
    }
    try rules.applyEvents(decision.events);

    const applied = appliedRoll(rules) orelse return error.InvalidToolProposal;
    return .{ .event = .{ .rolled = .{ .expr = applied.expr, .value = applied.value } } };
}

pub fn commitRound(store: *aggregate.Store, game: *aggregate.Game, clock: clock_mod.Clock) !u32 {
    try prepareGame(game, clock);
    const rules = &game.rules;
    try ensureResolution(rules, clock, game.players.items);

    var payload: std.ArrayList(u8) = .empty;
    defer payload.deinit(store.allocator);
    var first_kept: ?u32 = null;

    if (game.actions.items.len > 0) {
        for (game.actions.items) |action| {
            const kept = try resolveParticipant(game, action.player_id, action.text, clock);
            if (first_kept == null) first_kept = kept;
            if (payload.items.len > 0) try payload.append(store.allocator, ';');
            try payload.print(store.allocator, "{s}:{d}:1d100={d}", .{
                action.player_id,
                try checkTarget(game, action.player_id, action.text),
                kept,
            });
        }
    } else {
        for (game.players.items) |player| {
            if (player.departed) continue;
            const kept = try resolveParticipant(game, player.id, "", clock);
            if (first_kept == null) first_kept = kept;
            if (payload.items.len > 0) try payload.append(store.allocator, ';');
            try payload.print(store.allocator, "{s}:{d}:1d100={d}", .{
                player.id,
                try checkTarget(game, player.id, ""),
                kept,
            });
        }
    }

    if (first_kept == null or payload.items.len == 0) return error.InvalidToolProposal;
    const proposed = try rules.transact(.{ .propose_tool_state = .{
        .name = "rules/check",
        .payload = payload.items,
    } }, coreClock(clock), &rules.rng);
    defer trpg_core.session.freeResult(rules.allocator, proposed);

    const applied = parseAppliedRoll(rules.last_tool_payload) orelse return error.InvalidToolProposal;
    game.recorded_roll = applied;
    return applied;
}

pub fn releaseRetiredRules(game: *aggregate.Game) void {
    if (game.retired_rules) |*retired| {
        retired.deinit();
        game.retired_rules = null;
    }
}

pub fn prepareGame(game: *aggregate.Game, clock: clock_mod.Clock) !void {
    try bindCatalog(game);
    if (needsRosterRebuild(game)) {
        const rng_state = game.rules.rngState();
        const allocator = game.rules.allocator;
        var rebuilt = initRules(allocator, 1);
        rebuilt.restoreRng(rng_state);
        errdefer rebuilt.deinit();
        const previous = game.rules;
        game.rules = rebuilt;
        bindCatalog(game) catch |err| {
            game.rules = previous;
            return err;
        };
        releaseRetiredRules(game);
        game.retired_rules = previous;
    }
    ensurePlayable(&game.rules, clock, game.players.items) catch |err| {
        if (game.retired_rules) |previous| {
            game.rules.deinit();
            game.rules = previous;
            game.retired_rules = null;
            game.rules.catalog.characters = game.rule_defs[0..game.rule_def_len];
        }
        return err;
    };
}

fn needsRosterRebuild(game: *const aggregate.Game) bool {
    if (game.rules.phase == .lobby or game.rules.phase == .character_creation) return false;
    if (game.rules.phase == .resolution or game.rules.phase == .narration or game.rules.phase == .ending) return false;
    for (game.players.items) |player| {
        if (player.departed) continue;
        if (!hasActor(&game.rules, player.id)) return true;
    }
    return false;
}

pub fn restoreRules(
    rules: *trpg_core.Game,
    phase_name: []const u8,
    rng_state: trpg_core.RngState,
    tool_name: []const u8,
    tool_payload: []const u8,
    roll_expr: []const u8,
    roll_total: ?i32,
    players: []const aggregate.Player,
) !void {
    const clock = clock_mod.Clock{ .ptr = undefined, .nowFn = zeroNow };
    try ensurePlayable(rules, clock, players);
    const phase = std.meta.stringToEnum(trpg_core.Phase, phase_name) orelse return error.InvalidPhase;
    if (phase == .resolution or phase == .narration or phase == .ending) {
        try ensureResolution(rules, clock, players);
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

fn rulesFor(store: *aggregate.Store, game: ?*aggregate.Game) *trpg_core.Game {
    if (game) |current| return &current.rules;
    return &store.table_rules;
}

fn ensurePlayable(rules: *trpg_core.Game, clock: clock_mod.Clock, players: []const aggregate.Player) !void {
    if (rules.phase == .ending) return error.WrongPhase;
    if (rules.phase == .lobby) {
        try transact(rules, .begin_character_creation, clock);
    }
    if (rules.phase == .character_creation) {
        if (players.len == 0) {
            if (rules.actor_len == 0) try transact(rules, .{ .add_character = "host" }, clock);
        } else {
            if (players.len > trpg_core.session.max_characters) return error.CharacterCapacity;
            for (players) |player| {
                if (!characterIdOk(player.id)) return error.InvalidCharacterId;
                if (hasActor(rules, player.id)) continue;
                try transact(rules, .{ .add_character = player.id }, clock);
            }
        }
        try transact(rules, .begin_prologue, clock);
    }
    if (rules.phase == .prologue) try transact(rules, .begin_action_collection, clock);
}

fn ensureResolution(rules: *trpg_core.Game, clock: clock_mod.Clock, players: []const aggregate.Player) !void {
    try ensurePlayable(rules, clock, players);
    if (rules.phase == .prologue) try transact(rules, .begin_action_collection, clock);
    if (rules.phase == .narration) try transact(rules, .finish_narration, clock);
    if (rules.phase == .action_collection) try transact(rules, .begin_resolution, clock);
    if (rules.phase != .resolution) return error.WrongPhase;
}

fn resolveParticipant(game: *aggregate.Game, actor_id: []const u8, action_text: []const u8, clock: clock_mod.Clock) !u32 {
    const spec = try checkSpec(game, actor_id, action_text);
    const rules = &game.rules;
    const checked = try rules.transact(.{ .resolve_check = .{
        .actor_id = actor_id,
        .target = spec.target,
        .advantage = spec.advantage,
        .disadvantage = spec.disadvantage,
    } }, coreClock(clock), &rules.rng);
    defer trpg_core.session.freeResult(rules.allocator, checked);
    if (checked.events.len == 0 or checked.events[0].body != .check_resolved) return error.InvalidToolProposal;
    return checked.events[0].body.check_resolved.result.kept;
}

const CheckSpec = struct {
    target: i16,
    advantage: bool = false,
    disadvantage: bool = false,
};

fn checkSpec(game: *aggregate.Game, actor_id: []const u8, action_text: []const u8) !CheckSpec {
    const matched = try matchScenarioCheck(game.scenario_id, action_text);
    return .{
        .target = try checkTarget(game, actor_id, action_text),
        .advantage = matched.advantage,
        .disadvantage = matched.disadvantage,
    };
}

fn checkTarget(game: *aggregate.Game, actor_id: []const u8, action_text: []const u8) !i16 {
    const actor = actorById(&game.rules, actor_id) orelse return error.UnknownCharacter;
    const def = game.rules.catalog.characters[actor.def_index];
    const matched = try matchScenarioCheck(game.scenario_id, action_text);
    if (matched.attr) |attr| {
        return trpg_core.character.effectiveAttr(def, actor, game.rules.catalog.effects, attr);
    }
    if (trpg_core.character.findSkill(def, "spot")) |index| {
        return try trpg_core.character.skillValue(actor, index);
    }
    return trpg_core.character.effectiveAttr(def, actor, game.rules.catalog.effects, .intelligence);
}

const MatchedCheck = struct {
    attr: ?trpg_core.Attr = null,
    advantage: bool = false,
    disadvantage: bool = false,
};

pub fn matchScenarioCheck(scenario_id: []const u8, action_text: []const u8) !MatchedCheck {
    const scenario = scenario_pack.scenarioByName(engine.canonicalScenario(scenario_id)) orelse return .{};
    for (scenario.checks) |check| {
        if (action_text.len == 0) break;
        if (!containsIgnoreCase(action_text, check.id) and !containsIgnoreCase(action_text, check.attribute_id)) continue;
        return .{
            .attr = try mapAttribute(check.attribute_id),
            .advantage = check.advantage == .advantage,
            .disadvantage = check.advantage == .disadvantage,
        };
    }
    if (action_text.len == 0) return .{};
    const book = scenario_pack.rulebookByName(scenario.rulebook_id) orelse return .{};
    for (book.attributes) |attribute| {
        if (!containsIgnoreCase(action_text, attribute.id)) continue;
        return .{ .attr = try mapAttribute(attribute.id) };
    }
    return .{};
}

pub fn mapAttribute(attribute_id: []const u8) !trpg_core.Attr {
    if (std.mem.eql(u8, attribute_id, "might") or std.mem.eql(u8, attribute_id, "strength")) return .strength;
    if (std.mem.eql(u8, attribute_id, "agility") or std.mem.eql(u8, attribute_id, "craft") or std.mem.eql(u8, attribute_id, "dexterity")) return .dexterity;
    if (std.mem.eql(u8, attribute_id, "constitution")) return .constitution;
    if (std.mem.eql(u8, attribute_id, "mind") or std.mem.eql(u8, attribute_id, "intelligence")) return .intelligence;
    if (std.mem.eql(u8, attribute_id, "will") or std.mem.eql(u8, attribute_id, "wisdom")) return .wisdom;
    if (std.mem.eql(u8, attribute_id, "presence") or std.mem.eql(u8, attribute_id, "charisma")) return .charisma;
    return error.UnknownAttribute;
}

fn actorById(rules: *const trpg_core.Game, actor_id: []const u8) ?trpg_core.Character {
    var i: u8 = 0;
    while (i < rules.actor_len) : (i += 1) {
        const def = rules.catalog.characters[rules.actors[i].def_index];
        if (std.mem.eql(u8, def.id, actor_id)) return rules.actors[i];
    }
    return null;
}

fn hasActor(rules: *const trpg_core.Game, actor_id: []const u8) bool {
    return actorById(rules, actor_id) != null;
}

fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0 or haystack.len < needle.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return true;
    }
    return false;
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
    var clock = clock_mod.ManualClock{};
    const ok = try decide(&store, null, .{ .roll = "1d20" }, clock.clock(), 80);
    try std.testing.expect(ok.event == .rolled);
    try std.testing.expectEqualStrings("1d20", store.table_rules.last_roll_expr);
    try std.testing.expect(store.table_rules.last_roll != null);
    const before_phase = store.table_rules.phase;
    const before_rng = store.table_rules.rngState();
    const before_total = store.table_rules.last_roll.?.total;
    const bad = try decide(&store, null, .{ .roll = "1d20xyz" }, clock.clock(), 80);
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
    try prepareGame(game, clock.clock());
    defer releaseRetiredRules(game);
    var preview = game.rules.rng;
    const decided = try game.rules.decide(.{ .roll_dice = "1d20" }, .{ .now_ms = 0 }, &preview);
    defer trpg_core.session.freeResult(game.rules.allocator, decided);
    try std.testing.expect(decided.events[0].body == .dice_rolled);
    const expected = decided.events[0].body.dice_rolled;
    const decision = try commitRoll(&store, game, "1d20", clock.clock());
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
    try prepareGame(game, clock.clock());
    defer releaseRetiredRules(game);
    const phase = game.rules.phase;
    const rng_state = game.rules.rngState();
    const decision = try commitRoll(&store, game, "1d20xyz", clock.clock());
    try std.testing.expect(decision.event == .rejected);
    try std.testing.expect(game.rules.phase == phase);
    try std.testing.expectEqual(rng_state.s, game.rules.rngState().s);
    try std.testing.expectEqualStrings("", game.rules.last_roll_expr);
    try std.testing.expect(game.rules.last_roll == null);
    try std.testing.expectEqual(@as(u32, 0), game.recorded_roll);
}

test "commitRoll propagates an invalid character id" {
    var store = aggregate.Store.init(std.testing.allocator, 1, 60_000, 80);
    defer store.deinit();
    const game = try store.start("group:g1", "lantern", "host", "gate");
    var clock = clock_mod.ManualClock{};
    var long_id: [65]u8 = undefined;
    @memset(&long_id, 'x');
    try game.players.append(store.allocator, .{ .id = try store.allocator.dupe(u8, &long_id) });
    try std.testing.expectError(error.InvalidCharacterId, commitRoll(&store, game, "1d20", clock.clock()));
}

test "round check uses the acting player and character skill" {
    var store = aggregate.Store.init(std.testing.allocator, 1, 60_000, 80);
    defer store.deinit();
    const game = try store.start("group:g1", "lantern", "mem1", "gate");
    var clock = clock_mod.ManualClock{};
    try std.testing.expect(try store.begin(game, clock.clock()));
    _ = try store.submitAction(game, "mem1", "look around", clock.clock());
    try store.resolve(game, clock.clock());
    try std.testing.expect(std.mem.indexOf(u8, game.rules.last_tool_payload, "mem1:40:") != null);
    try std.testing.expect(std.mem.indexOf(u8, game.rules.last_tool_payload, "host") == null);
    try std.testing.expect(std.mem.indexOf(u8, game.last_resolution, "mem1") != null);
}

test "round resolution checks every submitted participant" {
    var store = aggregate.Store.init(std.testing.allocator, 1, 60_000, 80);
    defer store.deinit();
    const game = try store.start("group:g1", "lantern", "host", "gate");
    try std.testing.expect((try store.join(game, "p2")) == .joined);
    var clock = clock_mod.ManualClock{};
    try std.testing.expect(try store.begin(game, clock.clock()));
    _ = try store.submitAction(game, "host", "spot-theft", clock.clock());
    _ = try store.submitAction(game, "p2", "carry-oil", clock.clock());
    try store.resolve(game, clock.clock());
    try std.testing.expect(std.mem.indexOf(u8, game.rules.last_tool_payload, "host:40:") != null);
    try std.testing.expect(std.mem.indexOf(u8, game.rules.last_tool_payload, "p2:40:") != null);
    try std.testing.expect(std.mem.indexOf(u8, game.rules.last_tool_payload, ":50:") == null);
}

test "rulebook attributes map and unknown attributes fail" {
    try std.testing.expectEqual(trpg_core.Attr.strength, try mapAttribute("might"));
    try std.testing.expectEqual(trpg_core.Attr.dexterity, try mapAttribute("agility"));
    try std.testing.expectEqual(trpg_core.Attr.intelligence, try mapAttribute("mind"));
    try std.testing.expectEqual(trpg_core.Attr.wisdom, try mapAttribute("will"));
    try std.testing.expectEqual(trpg_core.Attr.charisma, try mapAttribute("presence"));
    try std.testing.expectEqual(trpg_core.Attr.dexterity, try mapAttribute("craft"));
    try std.testing.expectError(error.UnknownAttribute, mapAttribute("luck"));
}

test "matched agility and will checks use the mapped attributes" {
    const agility = try matchScenarioCheck("lantern", "use agility");
    try std.testing.expectEqual(trpg_core.Attr.dexterity, agility.attr.?);
    const will = try matchScenarioCheck("lantern", "hold with will");
    try std.testing.expectEqual(trpg_core.Attr.wisdom, will.attr.?);
    var store = aggregate.Store.init(std.testing.allocator, 1, 60_000, 80);
    defer store.deinit();
    const game = try store.start("group:g1", "lantern", "host", "gate");
    var clock = clock_mod.ManualClock{};
    try std.testing.expect(try store.begin(game, clock.clock()));
    _ = try store.submitAction(game, "host", "use agility", clock.clock());
    try store.resolve(game, clock.clock());
    try std.testing.expect(game.committed);
    try std.testing.expect(std.mem.indexOf(u8, game.rules.last_tool_payload, "host:40:") != null);
}
