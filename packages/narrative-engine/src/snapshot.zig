//! JSON and ZON encode/decode for narrative game state.

const std = @import("std");
const scene = @import("scene.zig");
const session_mod = @import("session.zig");
const world_mod = @import("world.zig");

pub const format_version: u32 = 1;

pub const BeatSnap = struct { id: []const u8, prompt: []const u8 };
pub const TransitionSnap = struct {
    to: []const u8,
    label: []const u8 = "",
    require_flag: ?[]const u8 = null,
    require_fact_key: ?[]const u8 = null,
    require_fact_value: ?[]const u8 = null,
};
pub const SceneSnap = struct {
    id: []const u8,
    title: []const u8,
    summary: []const u8 = "",
    beats: []const BeatSnap = &.{},
    transitions: []const TransitionSnap = &.{},
    npcs: []const []const u8 = &.{},
};
pub const PlayerSnap = struct { id: []const u8, name: []const u8, biography: []const u8 = "" };
pub const ClockSnap = struct { id: []const u8, value: u8, max: u8 };
pub const FlagSnap = struct {
    id: []const u8,
    value: bool,
    visibility: world_mod.Visibility = .public,
    owner: ?[]const u8 = null,
};
pub const FactSnap = struct {
    key: []const u8,
    value: []const u8,
    visibility: world_mod.Visibility = .public,
    owner: ?[]const u8 = null,
};
pub const StatSnap = struct { actor: []const u8, name: []const u8, value: i32 };
pub const PathSnap = struct {
    visibility: world_mod.PathVisibility,
    owner: ?[]const u8 = null,
    text: []const u8,
};

pub const Snapshot = struct {
    version: u32 = format_version,
    seed: u64,
    channel: session_mod.Channel,
    table_id: []const u8 = "",
    phase: session_mod.Phase,
    scene_index: u32,
    beat_index: u32,
    turn: u32,
    cursor: u32,
    round: u32,
    branch_id: u64 = 1,
    branch_parent: ?u64 = null,
    branch_leaf: u64 = 1,
    committed: bool = false,
    persisted: bool = false,
    scenes: []const SceneSnap,
    players: []const PlayerSnap,
    clocks: []const ClockSnap = &.{},
    flags: []const FlagSnap = &.{},
    facts: []const FactSnap = &.{},
    stats: []const StatSnap = &.{},
    path: []const PathSnap = &.{},
};

pub fn saveJson(session: *const session_mod.Session, gpa: std.mem.Allocator) ![]u8 {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const snap = try capture(session, arena_state.allocator());
    return std.json.Stringify.valueAlloc(gpa, snap, .{ .emit_null_optional_fields = false });
}

pub fn saveZon(session: *const session_mod.Session, gpa: std.mem.Allocator) ![]u8 {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const snap = try capture(session, arena_state.allocator());
    var allocating = std.Io.Writer.Allocating.init(gpa);
    errdefer allocating.deinit();
    try std.zon.stringify.serialize(snap, .{ .whitespace = true }, &allocating.writer);
    try allocating.writer.writeAll("\n");
    return allocating.toOwnedSlice();
}

pub fn loadJson(gpa: std.mem.Allocator, bytes: []const u8) !session_mod.Session {
    var parsed = try std.json.parseFromSlice(Snapshot, gpa, bytes, .{
        .ignore_unknown_fields = true,
        .allocate = .alloc_always,
    });
    defer parsed.deinit();
    return restore(gpa, parsed.value);
}

pub fn loadZon(gpa: std.mem.Allocator, bytes: []const u8) !session_mod.Session {
    const source = try gpa.dupeSentinel(u8, std.mem.trim(u8, bytes, " \t\r\n"), 0);
    defer gpa.free(source);
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    var diagnostics: std.zon.parse.Diagnostics = undefined;
    const snap = std.zon.parse.fromSlice(Snapshot, .{
        .gpa = gpa,
        .arena = arena_state.allocator(),
        .source = source,
        .diagnostics = &diagnostics,
    }) catch |err| switch (err) {
        error.OutOfMemory => return err,
        error.ParseZon => return error.ParseZon,
    };
    return restore(gpa, snap);
}

fn capture(session: *const session_mod.Session, arena: std.mem.Allocator) !Snapshot {
    const scenes = try arena.alloc(SceneSnap, session.narrative.scenes.len);
    for (session.narrative.scenes, 0..) |item, i| {
        const beats = try arena.alloc(BeatSnap, item.beats.len);
        for (item.beats, 0..) |beat, b| beats[b] = .{ .id = beat.id, .prompt = beat.prompt };
        const transitions = try arena.alloc(TransitionSnap, item.transitions.len);
        for (item.transitions, 0..) |transition, t| {
            transitions[t] = .{
                .to = transition.to,
                .label = transition.label,
                .require_flag = transition.require_flag,
                .require_fact_key = transition.require_fact_key,
                .require_fact_value = transition.require_fact_value,
            };
        }
        const npcs = try arena.alloc([]const u8, item.npcs.len);
        for (item.npcs, 0..) |npc, n| npcs[n] = npc;
        scenes[i] = .{
            .id = item.id,
            .title = item.title,
            .summary = item.summary,
            .beats = beats,
            .transitions = transitions,
            .npcs = npcs,
        };
    }
    const players = try arena.alloc(PlayerSnap, session.narrative.queue.players.items.len);
    for (session.narrative.queue.players.items, 0..) |player, i| {
        players[i] = .{ .id = player.id, .name = player.name, .biography = player.biography };
    }
    const clocks = try arena.alloc(ClockSnap, session.narrative.world.clocks.items.len);
    for (session.narrative.world.clocks.items, 0..) |clock, i| {
        clocks[i] = .{ .id = clock.id, .value = clock.value, .max = clock.max };
    }
    const flags = try arena.alloc(FlagSnap, session.narrative.world.flags.items.len);
    for (session.narrative.world.flags.items, 0..) |flag, i| {
        flags[i] = .{ .id = flag.id, .value = flag.value, .visibility = flag.visibility, .owner = flag.owner };
    }
    const facts = try arena.alloc(FactSnap, session.narrative.world.facts.items.len);
    for (session.narrative.world.facts.items, 0..) |fact, i| {
        facts[i] = .{ .key = fact.key, .value = fact.value, .visibility = fact.visibility, .owner = fact.owner };
    }
    const stats = try arena.alloc(StatSnap, session.narrative.world.stats.items.len);
    for (session.narrative.world.stats.items, 0..) |stat, i| {
        stats[i] = .{ .actor = stat.actor, .name = stat.name, .value = stat.value };
    }
    const path = try arena.alloc(PathSnap, session.narrative.path.items.len);
    for (session.narrative.path.items, 0..) |entry, i| {
        path[i] = .{ .visibility = entry.visibility, .owner = entry.owner, .text = entry.text };
    }
    return .{
        .seed = session.seed,
        .channel = session.channel,
        .table_id = session.table_id,
        .phase = session.narrative.phase,
        .scene_index = @intCast(session.narrative.scene_index),
        .beat_index = session.narrative.beat_index,
        .turn = session.narrative.turn,
        .cursor = @intCast(session.narrative.queue.cursor),
        .round = session.narrative.queue.round,
        .branch_id = session.branch.id,
        .branch_parent = session.branch.parent_id,
        .branch_leaf = session.branch.leaf_id,
        .committed = session.narrative.committed,
        .persisted = session.narrative.persisted,
        .scenes = scenes,
        .players = players,
        .clocks = clocks,
        .flags = flags,
        .facts = facts,
        .stats = stats,
        .path = path,
    };
}

fn restore(gpa: std.mem.Allocator, snap: Snapshot) !session_mod.Session {
    if (snap.version != format_version) return error.UnsupportedVersion;
    if (snap.scenes.len == 0 or snap.players.len == 0) return error.InvalidSnapshot;
    if (snap.scene_index >= snap.scenes.len) return error.InvalidSnapshot;

    const scenes = try gpa.alloc(scene.SceneDef, snap.scenes.len);
    var filled: usize = 0;
    defer {
        var i: usize = 0;
        while (i < filled) : (i += 1) {
            gpa.free(scenes[i].beats);
            gpa.free(scenes[i].transitions);
            gpa.free(scenes[i].npcs);
        }
        gpa.free(scenes);
    }
    for (snap.scenes, 0..) |item, i| {
        const beats = try gpa.alloc(scene.BeatDef, item.beats.len);
        for (item.beats, 0..) |beat, b| beats[b] = .{ .id = beat.id, .prompt = beat.prompt };
        const transitions = gpa.alloc(scene.TransitionDef, item.transitions.len) catch |err| {
            gpa.free(beats);
            return err;
        };
        for (item.transitions, 0..) |transition, t| {
            transitions[t] = .{
                .to = transition.to,
                .label = transition.label,
                .require_flag = transition.require_flag,
                .require_fact_key = transition.require_fact_key,
                .require_fact_value = transition.require_fact_value,
            };
        }
        const npcs = gpa.alloc([]const u8, item.npcs.len) catch |err| {
            gpa.free(beats);
            gpa.free(transitions);
            return err;
        };
        for (item.npcs, 0..) |npc, n| npcs[n] = npc;
        scenes[i] = .{
            .id = item.id,
            .title = item.title,
            .summary = item.summary,
            .beats = beats,
            .transitions = transitions,
            .npcs = npcs,
        };
        filled = i + 1;
    }

    const players = try gpa.alloc(session_mod.PlayerDef, snap.players.len);
    defer gpa.free(players);
    for (snap.players, 0..) |player, i| {
        players[i] = .{ .id = player.id, .name = player.name, .biography = player.biography };
    }
    const clocks = try gpa.alloc(session_mod.ClockDef, snap.clocks.len);
    defer gpa.free(clocks);
    for (snap.clocks, 0..) |clock, i| clocks[i] = .{ .id = clock.id, .value = clock.value, .max = clock.max };

    var session = try session_mod.Session.init(gpa, .{
        .graph = .{ .start = snap.scenes[snap.scene_index].id, .scenes = scenes },
        .channel = snap.channel,
        .players = players,
        .clocks = clocks,
        .seed = snap.seed,
        .table_id = snap.table_id,
    });
    errdefer session.deinit();
    session.narrative.scene_index = snap.scene_index;
    session.narrative.beat_index = snap.beat_index;
    session.narrative.turn = snap.turn;
    session.narrative.phase = snap.phase;
    session.narrative.queue.cursor = snap.cursor;
    session.narrative.queue.round = snap.round;
    session.branch = .{ .id = snap.branch_id, .parent_id = snap.branch_parent, .leaf_id = snap.branch_leaf };
    session.narrative.committed = snap.committed;
    session.narrative.persisted = snap.persisted;
    for (snap.flags) |flag| try session.narrative.world.setFlagVis(gpa, flag.id, flag.value, flag.visibility, flag.owner);
    for (snap.facts) |fact| try session.narrative.world.setFactVis(gpa, fact.key, fact.value, fact.visibility, fact.owner);
    for (snap.stats) |stat| try session.narrative.world.commitStat(gpa, stat.actor, stat.name, stat.value);
    for (snap.path) |entry| try session.appendPath(entry.visibility, entry.owner, entry.text);
    return session;
}

test "JSON and ZON snapshots restore narrative state and branch cursor" {
    const gpa = std.testing.allocator;
    var session = try session_mod.Session.init(gpa, .{
        .graph = session_mod.sampleGraph(),
        .channel = .group,
        .players = &.{
            .{ .id = "u1", .name = "Ada", .biography = "locksmith" },
            .{ .id = "u2", .name = "Bea" },
        },
        .clocks = &.{.{ .id = "alarm", .value = 1, .max = 4 }},
        .seed = 99,
    });
    defer session.deinit();
    try session.narrative.world.setFlag(gpa, "unlocked", true);
    try session.narrative.world.setFactVis(gpa, "secret", "cellar", .hidden, null);
    session.branch.advanceLinear();

    const json = try saveJson(&session, gpa);
    defer gpa.free(json);
    var loaded = try loadJson(gpa, json);
    defer loaded.deinit();
    try std.testing.expect(loaded.narrative.world.flagValue("unlocked"));
    try std.testing.expectEqualStrings("cellar", loaded.narrative.world.factValue("secret").?);
    try std.testing.expectEqual(@as(u64, 2), loaded.branch.leaf_id);
    try std.testing.expectEqualStrings("locksmith", loaded.narrative.queue.players.items[0].biography);

    const zon = try saveZon(&session, gpa);
    defer gpa.free(zon);
    var loaded_zon = try loadZon(gpa, zon);
    defer loaded_zon.deinit();
    try std.testing.expectEqual(@as(u8, 1), loaded_zon.narrative.world.findClock("alarm").?.value);
}
