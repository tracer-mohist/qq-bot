//! Live adapters from `packages/trpg-core`, `packages/scenario-pack`,
//! and `packages/narrative-engine` onto application ports.

const std = @import("std");
const Allocator = std.mem.Allocator;
const ports = @import("../ports.zig");
const trpg_core = @import("trpg_core");
const scenario_pack = @import("scenario_pack");
const narrative_engine = @import("narrative_engine");

pub const Live = struct {
    rng: trpg_core.Rng = trpg_core.Rng.init(1),

    pub fn engines(self: *Live) ports.Engines {
        return .{
            .trpg = .{ .ptr = self, .rollFn = roll },
            .scenarios = .{
                .ptr = self,
                .startSceneFn = startScene,
                .knownFn = known,
            },
            .narrative = .{ .ptr = self, .advanceFn = advance },
        };
    }
};

pub fn canonicalScenario(scenario_id: []const u8) []const u8 {
    if (scenario_id.len == 0 or std.mem.eql(u8, scenario_id, "lantern")) return "lantern-watch";
    return scenario_id;
}

fn known(_: *anyopaque, scenario_id: []const u8) bool {
    return scenario_pack.scenarioByName(canonicalScenario(scenario_id)) != null;
}

fn startScene(_: *anyopaque, scenario_id: []const u8) ?[]const u8 {
    const scenario = scenario_pack.scenarioByName(canonicalScenario(scenario_id)) orelse return null;
    return scenario.start_scene;
}

fn roll(ptr: *anyopaque, allocator: Allocator, expr: []const u8) Allocator.Error![]u8 {
    const self: *Live = @ptrCast(@alignCast(ptr));
    const source = if (std.mem.trim(u8, expr, " \t").len == 0) "1d20" else expr;
    const rolled = trpg_core.rollDice(&self.rng, source) catch {
        return std.fmt.allocPrint(allocator, "invalid dice", .{});
    };
    return std.fmt.allocPrint(allocator, "{s}={d}", .{ source, rolled.total });
}

fn advance(_: *anyopaque, allocator: Allocator, request: ports.NarrativeRequest) Allocator.Error!ports.NarrativeResult {
    const scenario = scenario_pack.scenarioByName(canonicalScenario(request.scenario_id)) orelse {
        return .{
            .scene_id = try allocator.dupe(u8, request.scene_id),
            .reply = try allocator.dupe(u8, "unknown scenario"),
        };
    };
    const next = nextScene(scenario, request.scene_id, request.player_text);
    const location = scenario_pack.lookupLocation(scenario.id, next, .public);
    const scene_text = if (location) |view| view.body else scenario.summary;

    var session = openSession(allocator, scenario, request.scene_id) catch {
        const reply = if (request.last_roll.len > 0)
            try std.fmt.allocPrint(allocator, "[{s}] {s} ({s})", .{ next, scene_text, request.last_roll })
        else
            try std.fmt.allocPrint(allocator, "[{s}] {s}", .{ next, scene_text });
        return .{ .scene_id = try allocator.dupe(u8, next), .reply = reply };
    };
    defer session.deinit();

    var trace = narrative_engine.deliberation.run(&session, allocator, .{ .world = .{ .location = .{ .id = next } } }) catch null;
    defer if (trace) |*value| value.deinit(allocator);

    const narrated = narrative_engine.fallbackNarration(&session, allocator) catch try allocator.dupe(u8, scene_text);
    defer allocator.free(narrated);
    const reply = if (request.last_roll.len > 0)
        try std.fmt.allocPrint(allocator, "[{s}] {s} ({s})", .{ next, narrated, request.last_roll })
    else
        try std.fmt.allocPrint(allocator, "[{s}] {s}", .{ next, narrated });
    return .{
        .scene_id = try allocator.dupe(u8, next),
        .reply = reply,
    };
}

fn nextScene(scenario: scenario_pack.Scenario, scene_id: []const u8, player_text: []const u8) []const u8 {
    const current = findScene(scenario, scene_id) orelse return scenario.start_scene;
    for (current.exits) |exit| {
        if (containsIgnoreCase(player_text, exit.action) or containsIgnoreCase(player_text, exit.to)) return exit.to;
    }
    if (current.exits.len > 0 and (containsIgnoreCase(player_text, "enter") or containsIgnoreCase(player_text, "go"))) {
        return current.exits[0].to;
    }
    return current.id;
}

fn findScene(scenario: scenario_pack.Scenario, scene_id: []const u8) ?scenario_pack.Scene {
    for (scenario.scenes) |scene| {
        if (std.mem.eql(u8, scene.id, scene_id)) return scene;
    }
    return null;
}

pub fn openSession(allocator: Allocator, scenario: scenario_pack.Scenario, scene_id: []const u8) !narrative_engine.Session {
    const scenes = try allocator.alloc(narrative_engine.scene.SceneDef, scenario.scenes.len);
    defer allocator.free(scenes);
    var transition_store: std.ArrayList([]narrative_engine.scene.TransitionDef) = .empty;
    defer {
        for (transition_store.items) |items| allocator.free(items);
        transition_store.deinit(allocator);
    }
    for (scenario.scenes, 0..) |scene, i| {
        const transitions = try allocator.alloc(narrative_engine.scene.TransitionDef, scene.exits.len);
        try transition_store.append(allocator, transitions);
        for (scene.exits, 0..) |exit, j| {
            transitions[j] = .{ .to = exit.to, .label = exit.action };
        }
        scenes[i] = .{
            .id = scene.id,
            .title = scene.title,
            .summary = scene.body,
            .transitions = transitions,
            .npcs = scene.npc_ids,
        };
    }
    const start = if (findScene(scenario, scene_id) != null) scene_id else scenario.start_scene;
    return narrative_engine.Session.init(allocator, .{
        .graph = .{ .start = start, .scenes = scenes },
        .channel = if (scenario.mode == .c2c) .c2c else .group,
        .players = &.{.{ .id = "player", .name = "player", .biography = "" }},
        .seed = 1,
    });
}

fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0 or haystack.len < needle.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return true;
    }
    return false;
}

test "scenario pack start and trpg-core dice" {
    var live = Live{};
    const engines = live.engines();
    try std.testing.expect(engines.scenarios.known("lantern"));
    try std.testing.expect(engines.scenarios.known("lantern-watch"));
    try std.testing.expectEqualStrings("gate", engines.scenarios.startScene("lantern").?);
    const rolled = try engines.trpg.roll(std.testing.allocator, "2d6");
    defer std.testing.allocator.free(rolled);
    try std.testing.expect(std.mem.startsWith(u8, rolled, "2d6="));
}

test "narrative advances from the gate" {
    var live = Live{};
    const engines = live.engines();
    var result = try engines.narrative.advance(std.testing.allocator, .{
        .scenario_id = "lantern-watch",
        .scene_id = "gate",
        .player_text = "enter",
    });
    defer result.deinit(std.testing.allocator);
    try std.testing.expect(result.scene_id.len > 0);
    try std.testing.expect(result.reply.len > 0);
}
