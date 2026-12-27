//! Visibility-filtered world, location, NPC, and lore lookups.
//!
//! The app loads scenario data and injects views. `narrative-engine` does not
//! import this package. Lookups are pure and replay-safe. This module does not
//! own `tool_tree`, deliberation, or history storage.

const std = @import("std");
const schema = @import("schema.zig");
const catalog = @import("catalog.zig");
const lore_search = @import("lore.zig");

/// Reader role used to filter lore and GM-only notes.
pub const Reader = enum {
    public,
    player,
    gm,
};

pub const WorldView = struct {
    id: []const u8,
    title: []const u8,
};

/// Upper bound for lore ids retained on one location view.
pub const max_location_lore_ids: usize = 32;

pub const LocationView = struct {
    scenario_id: []const u8,
    id: []const u8,
    title: []const u8,
    body: []const u8,
    npc_ids: []const []const u8,
    item_ids: []const []const u8,
    lore_id_buf: [max_location_lore_ids][]const u8,
    lore_id_count: usize,
    exits: []const schema.Exit,
    ending_id: ?[]const u8,
    gm_notes: ?[]const u8,

    /// Lore ids visible to the reader that produced this view.
    pub fn loreIds(self: *const LocationView) []const []const u8 {
        return self.lore_id_buf[0..self.lore_id_count];
    }
};

pub const NpcView = struct {
    id: []const u8,
    name: []const u8,
    race: []const u8,
    tier: u8,
    public_bio: []const u8,
    hidden_notes: ?[]const u8,
};

pub const LoreView = struct {
    id: []const u8,
    title: []const u8,
    body: []const u8,
    tags: []const []const u8,
    visibility: schema.Visibility,
};

pub fn world() WorldView {
    return worldOf(catalog.world_data);
}

pub fn worldOf(pack_world: schema.World) WorldView {
    return .{
        .id = pack_world.id,
        .title = pack_world.title,
    };
}

pub fn location(scenario_id: []const u8, location_id: []const u8, reader: Reader) ?LocationView {
    const scenario = catalog.scenarioByName(scenario_id) orelse return null;
    return locationOf(scenario, location_id, reader);
}

pub fn locationOf(scenario: schema.Scenario, location_id: []const u8, reader: Reader) ?LocationView {
    for (scenario.scenes) |scene| {
        if (!std.mem.eql(u8, scene.id, location_id)) continue;
        var lore_id_buf: [max_location_lore_ids][]const u8 = @splat("");
        const lore_id_count = copyVisibleLoreIds(catalog.world_data, scene.lore_ids, reader, &lore_id_buf);
        return .{
            .scenario_id = scenario.id,
            .id = scene.id,
            .title = scene.title,
            .body = scene.body,
            .npc_ids = scene.npc_ids,
            .item_ids = scene.item_ids,
            .lore_id_buf = lore_id_buf,
            .lore_id_count = lore_id_count,
            .exits = scene.exits,
            .ending_id = scene.ending_id,
            .gm_notes = if (reader == .gm) scene.gm_notes else null,
        };
    }
    return null;
}

pub fn npc(id: []const u8, reader: Reader) ?NpcView {
    return npcOf(catalog.world_data, id, reader);
}

pub fn npcOf(pack_world: schema.World, id: []const u8, reader: Reader) ?NpcView {
    for (pack_world.npcs) |entry| {
        if (!std.mem.eql(u8, entry.id, id)) continue;
        return .{
            .id = entry.id,
            .name = entry.name,
            .race = entry.race,
            .tier = entry.tier,
            .public_bio = entry.public_bio,
            .hidden_notes = if (reader == .gm) entry.hidden_notes else null,
        };
    }
    return null;
}

pub fn lore(id: []const u8, reader: Reader) ?LoreView {
    return loreOf(catalog.world_data, id, reader);
}

pub fn loreOf(pack_world: schema.World, id: []const u8, reader: Reader) ?LoreView {
    for (pack_world.lore) |entry| {
        if (!std.mem.eql(u8, entry.id, id)) continue;
        if (!visibleTo(entry.visibility, reader)) return null;
        return .{
            .id = entry.id,
            .title = entry.title,
            .body = entry.body,
            .tags = entry.tags,
            .visibility = entry.visibility,
        };
    }
    return null;
}

pub fn searchLore(
    allocator: std.mem.Allocator,
    pack_world: schema.World,
    query: []const u8,
    reader: Reader,
) std.mem.Allocator.Error![]lore_search.Hit {
    return lore_search.search(allocator, pack_world, query, .{
        .include_player = reader == .player or reader == .gm,
        .include_gm = reader == .gm,
    });
}

pub fn visibleTo(visibility: schema.Visibility, reader: Reader) bool {
    return switch (visibility) {
        .public => true,
        .player => reader == .player or reader == .gm,
        .gm => reader == .gm,
    };
}

fn copyVisibleLoreIds(
    pack_world: schema.World,
    lore_ids: []const []const u8,
    reader: Reader,
    out: *[max_location_lore_ids][]const u8,
) usize {
    var count: usize = 0;
    for (lore_ids) |lore_id| {
        if (!loreIdVisibleTo(pack_world, lore_id, reader)) continue;
        if (count == out.len) break;
        out[count] = lore_id;
        count += 1;
    }
    return count;
}

fn loreIdVisibleTo(pack_world: schema.World, lore_id: []const u8, reader: Reader) bool {
    for (pack_world.lore) |entry| {
        if (!std.mem.eql(u8, entry.id, lore_id)) continue;
        return visibleTo(entry.visibility, reader);
    }
    return false;
}

fn viewHasLoreId(view: LocationView, lore_id: []const u8) bool {
    for (view.loreIds()) |visible_id| {
        if (std.mem.eql(u8, visible_id, lore_id)) return true;
    }
    return false;
}

test "world and location lookups hide gm notes from public readers" {
    const view = world();
    try std.testing.expectEqualStrings("river-lanterns", view.id);

    const public_dock = location("night-ferry", "dock", .public).?;
    try std.testing.expectEqualStrings("湿码头", public_dock.title);
    try std.testing.expect(public_dock.gm_notes == null);

    const gm_dock = location("night-ferry", "dock", .gm).?;
    try std.testing.expect(gm_dock.gm_notes != null);
    try std.testing.expect(location("night-ferry", "missing", .gm) == null);
}

test "public and player location views hide gm lore ids" {
    const readers = [_]Reader{ .public, .player };
    for (readers) |reader| {
        const cabin = location("night-ferry", "cabin", reader).?;
        try std.testing.expect(!viewHasLoreId(cabin, "missing-passenger"));
        try std.testing.expectEqual(@as(usize, 0), cabin.loreIds().len);

        const hold = location("night-ferry", "hold", reader).?;
        try std.testing.expect(!viewHasLoreId(hold, "ferry-hold-secret"));
        try std.testing.expectEqual(@as(usize, 0), hold.loreIds().len);

        const injected_cabin = locationOf(catalog.night_ferry, "cabin", reader).?;
        try std.testing.expect(!viewHasLoreId(injected_cabin, "missing-passenger"));
        const injected_hold = locationOf(catalog.night_ferry, "hold", reader).?;
        try std.testing.expect(!viewHasLoreId(injected_hold, "ferry-hold-secret"));
    }

    const public_dock = location("night-ferry", "dock", .public).?;
    try std.testing.expect(viewHasLoreId(public_dock, "night-ferry-route"));

    const gm_cabin = location("night-ferry", "cabin", .gm).?;
    try std.testing.expect(viewHasLoreId(gm_cabin, "missing-passenger"));
    const gm_hold = location("night-ferry", "hold", .gm).?;
    try std.testing.expect(viewHasLoreId(gm_hold, "ferry-hold-secret"));
}

test "npc lookup hides notes unless the reader is gm" {
    const public_npc = npc("ferry-clerk", .public).?;
    try std.testing.expectEqualStrings("船吏周衡", public_npc.name);
    try std.testing.expect(public_npc.hidden_notes == null);

    const gm_npc = npc("ferry-clerk", .gm).?;
    try std.testing.expect(gm_npc.hidden_notes != null);
    try std.testing.expect(npc("no-such-npc", .gm) == null);
}

test "lore lookup respects public player and gm visibility" {
    try std.testing.expect(lore("night-ferry-route", .public) != null);
    try std.testing.expect(lore("missing-passenger", .public) == null);
    try std.testing.expect(lore("missing-passenger", .player) == null);
    try std.testing.expect(lore("missing-passenger", .gm) != null);
    try std.testing.expect(lore("ferry-ticket-stub", .public) == null);
    try std.testing.expect(lore("ferry-ticket-stub", .player) != null);
}

test "injected world search stays lexical and reader-filtered" {
    const allocator = std.testing.allocator;
    const public_hits = try searchLore(allocator, catalog.world_data, "船票", .public);
    defer allocator.free(public_hits);
    for (public_hits) |hit| {
        try std.testing.expect(hit.visibility == .public);
    }

    const player_hits = try searchLore(allocator, catalog.world_data, "船票背面", .player);
    defer allocator.free(player_hits);
    try std.testing.expect(player_hits.len >= 1);
    try std.testing.expectEqualStrings("ferry-ticket-stub", player_hits[0].id);
}
