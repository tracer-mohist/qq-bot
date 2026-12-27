//! Tool-tree adapter over `packages/narrative-engine` and `packages/scenario-pack`.
//!
//! Tools register at startup. Lookups are replay-safe. State proposals become
//! intents for `trpg-core` decide plus apply. Tools never send QQ messages.

const std = @import("std");
const Allocator = std.mem.Allocator;
const decide_mod = @import("decide.zig");
const aggregate = @import("aggregate.zig");
const clock_mod = @import("../runtime/clock.zig");
const engine = @import("engine.zig");
const narrative_engine = @import("narrative_engine");
const scenario_pack = @import("scenario_pack");

pub const max_children: u8 = 7;

pub const RecordedLookup = struct {
    path: []u8,
    result: []u8,
};

pub const Store = struct {
    allocator: Allocator,
    lookups: std.ArrayList(RecordedLookup) = .empty,
    intents: std.ArrayList([]u8) = .empty,

    pub fn init(allocator: Allocator) Store {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *Store) void {
        for (self.lookups.items) |item| {
            self.allocator.free(item.path);
            self.allocator.free(item.result);
        }
        self.lookups.deinit(self.allocator);
        for (self.intents.items) |intent| self.allocator.free(intent);
        self.intents.deinit(self.allocator);
        self.* = undefined;
    }

    pub fn recordedLookup(self: *Store, path: []const u8) ?[]const u8 {
        for (self.lookups.items) |item| {
            if (std.mem.eql(u8, item.path, path)) return item.result;
        }
        return null;
    }

    pub fn recordLookup(self: *Store, path: []const u8, result: []const u8) Allocator.Error!void {
        if (self.recordedLookup(path)) |_| return;
        try self.lookups.append(self.allocator, .{
            .path = try self.allocator.dupe(u8, path),
            .result = try self.allocator.dupe(u8, result),
        });
    }

    pub fn recordIntent(self: *Store, intent: []const u8) Allocator.Error!void {
        try self.intents.append(self.allocator, try self.allocator.dupe(u8, intent));
    }

    pub fn encode(self: *Store, allocator: Allocator) Allocator.Error![]u8 {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(allocator);
        for (self.lookups.items) |item| {
            try out.appendSlice(allocator, "L ");
            try out.appendSlice(allocator, item.path);
            try out.append(allocator, '\t');
            try out.appendSlice(allocator, item.result);
            try out.append(allocator, '\n');
        }
        for (self.intents.items) |intent| {
            try out.appendSlice(allocator, "I ");
            try out.appendSlice(allocator, intent);
            try out.append(allocator, '\n');
        }
        return out.toOwnedSlice(allocator);
    }

    pub fn load(self: *Store, bytes: []const u8) Allocator.Error!void {
        var lines = std.mem.splitScalar(u8, bytes, '\n');
        while (lines.next()) |line| {
            if (line.len < 2) continue;
            if (std.mem.startsWith(u8, line, "L ")) {
                const rest = line[2..];
                const tab = std.mem.indexOfScalar(u8, rest, '\t') orelse continue;
                try self.recordLookup(rest[0..tab], rest[tab + 1 ..]);
            } else if (std.mem.startsWith(u8, line, "I ")) {
                try self.recordIntent(line[2..]);
            }
        }
    }
};

pub fn childCount(path: []const u8) u8 {
    if (std.mem.eql(u8, path, "root")) return @intCast(narrative_engine.tool_tree.tree.children.len);
    for (narrative_engine.tool_tree.tree.children) |node| {
        if (std.mem.eql(u8, node.name, path)) return @intCast(node.children.len);
    }
    return 0;
}

pub fn validateCatalog() bool {
    narrative_engine.tool_tree.validateTree(narrative_engine.tool_tree.tree, 0) catch return false;
    return true;
}

pub fn lookup(store: *Store, path: []const u8, scenario_text: []const u8) Allocator.Error![]const u8 {
    if (store.recordedLookup(path)) |recorded| return recorded;
    const result = try lookupLive(store.allocator, path, scenario_text);
    defer store.allocator.free(result);
    try store.recordLookup(path, result);
    return store.recordedLookup(path).?;
}

fn lookupLive(allocator: Allocator, path: []const u8, scenario_text: []const u8) Allocator.Error![]u8 {
    const scenario_id = engine.canonicalScenario(scenario_text);
    const scenario = scenario_pack.scenarioByName(scenario_id);
    if (std.mem.eql(u8, path, "world/lore")) {
        if (scenario) |pack| {
            if (pack.scenes.len > 0 and pack.scenes[0].lore_ids.len > 0) {
                if (scenario_pack.lookupLore(pack.scenes[0].lore_ids[0], .gm)) |lore| {
                    return allocator.dupe(u8, lore.body);
                }
            }
        }
        const hits = try scenario_pack.searchLore(allocator, scenario_text, .{ .include_gm = true });
        defer allocator.free(hits);
        if (hits.len > 0) {
            if (scenario_pack.lookupLore(hits[0].id, .gm)) |lore| return allocator.dupe(u8, lore.body);
            return allocator.dupe(u8, hits[0].title);
        }
        return allocator.dupe(u8, scenario_pack.lookupWorld().title);
    }
    if (std.mem.eql(u8, path, "world") or std.mem.eql(u8, path, "world/location")) {
        if (scenario) |pack| {
            if (scenario_pack.lookupLocation(pack.id, pack.start_scene, .gm)) |location| {
                return allocator.dupe(u8, location.body);
            }
        }
        return allocator.dupe(u8, scenario_pack.lookupWorld().title);
    }
    if (narrative_engine.tool_tree.parseName(path)) |tool_id| {
        if (scenario) |pack| {
            var session = engine.openSession(allocator, pack, pack.start_scene) catch {
                return allocator.dupe(u8, path);
            };
            defer session.deinit();
            const args = toolArgs(tool_id, pack);
            const looked = narrative_engine.tool_tree.lookup(&session, args) catch {
                return allocator.dupe(u8, path);
            };
            return allocator.dupe(u8, looked.text);
        }
    }
    return allocator.dupe(u8, path);
}

fn toolArgs(tool_id: narrative_engine.tool_tree.ToolId, scenario: scenario_pack.Scenario) narrative_engine.tool_tree.Args {
    return switch (tool_id) {
        .world => |leaf| switch (leaf) {
            .location => .{ .world = .{ .location = .{ .id = scenario.start_scene } } },
            .npc => .{ .world = .{ .npc = .{ .id = if (scenario.scenes.len > 0 and scenario.scenes[0].npc_ids.len > 0) scenario.scenes[0].npc_ids[0] else "npc" } } },
            .lore => .{ .world = .{ .lore = .{ .key = if (scenario.scenes.len > 0 and scenario.scenes[0].lore_ids.len > 0) scenario.scenes[0].lore_ids[0] else "lore" } } },
        },
        .rules => |leaf| switch (leaf) {
            .dice => .{ .rules = .{ .dice = .{ .expr = "1d100" } } },
            .check => .{ .rules = .{ .check = .{ .actor = "player", .expr = "1d100" } } },
            .status => .{ .rules = .{ .status = .{ .actor = "player", .name = "hp" } } },
        },
        .session => |leaf| switch (leaf) {
            .task => .{ .session = .{ .task = .{ .id = "keep-lanterns" } } },
            .crisis => .{ .session = .{ .crisis = .{ .id = "oil-low" } } },
        },
    };
}

pub fn proposeDice(
    store: *Store,
    games: *aggregate.Store,
    game: ?*aggregate.Game,
    expr: []const u8,
    clock: clock_mod.Clock,
    rng: *std.Random.DefaultPrng,
) Allocator.Error!decide_mod.Decision {
    try store.recordIntent(expr);
    if (game) |current| {
        if (scenario_pack.scenarioByName(engine.canonicalScenario(current.scenario_id))) |pack| {
            var session = engine.openSession(store.allocator, pack, current.scene_id) catch {
                return decide_mod.decide(games, game, .{ .roll = expr }, clock, rng, 80);
            };
            defer session.deinit();
            _ = narrative_engine.tool_tree.lookup(&session, .{ .rules = .{ .dice = .{ .expr = expr } } }) catch {};
        }
    }
    return decide_mod.decide(games, game, .{ .roll = expr }, clock, rng, 80);
}

test "tool tree respects the seven-child cap" {
    try std.testing.expect(validateCatalog());
    try std.testing.expect(childCount("world") <= max_children);
}

test "lookup replay returns the recorded result" {
    var store = Store.init(std.testing.allocator);
    defer store.deinit();
    const first = try lookup(&store, "world/lore", "lantern-watch");
    const second = try lookup(&store, "world/lore", "changed");
    try std.testing.expectEqualStrings(first, second);
    try std.testing.expect(first.len > 0);
}
