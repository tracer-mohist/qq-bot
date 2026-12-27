//! Scene graph definitions and transition checks.

const std = @import("std");

pub const max_id_len: usize = 64;
pub const max_scenes: usize = 64;
pub const max_beats: usize = 32;
pub const max_transitions: usize = 16;

pub const BeatDef = struct {
    id: []const u8,
    prompt: []const u8,
};

pub const TransitionDef = struct {
    to: []const u8,
    label: []const u8 = "",
    require_flag: ?[]const u8 = null,
    require_fact_key: ?[]const u8 = null,
    require_fact_value: ?[]const u8 = null,
};

pub const SceneDef = struct {
    id: []const u8,
    title: []const u8,
    summary: []const u8 = "",
    beats: []const BeatDef = &.{},
    transitions: []const TransitionDef = &.{},
    npcs: []const []const u8 = &.{},
};

pub const GraphDef = struct {
    start: []const u8,
    scenes: []const SceneDef,
};

pub const GraphError = error{
    EmptyGraph,
    TooManyScenes,
    DuplicateScene,
    UnknownStart,
    UnknownTarget,
    InvalidId,
    TooManyBeats,
    TooManyTransitions,
    DuplicateBeat,
};

pub fn validId(id: []const u8) bool {
    if (id.len == 0 or id.len > max_id_len) return false;
    for (id) |c| {
        const ok = std.ascii.isAlphanumeric(c) or c == '_' or c == '-' or c == '.' or c == ':';
        if (!ok) return false;
    }
    return true;
}

pub fn findScene(scenes: []const SceneDef, id: []const u8) ?usize {
    for (scenes, 0..) |scene, i| {
        if (std.mem.eql(u8, scene.id, id)) return i;
    }
    return null;
}

pub fn validateGraph(graph: GraphDef) GraphError!void {
    if (graph.scenes.len == 0) return error.EmptyGraph;
    if (graph.scenes.len > max_scenes) return error.TooManyScenes;
    if (!validId(graph.start)) return error.InvalidId;
    if (findScene(graph.scenes, graph.start) == null) return error.UnknownStart;

    for (graph.scenes, 0..) |scene, i| {
        if (!validId(scene.id)) return error.InvalidId;
        if (scene.beats.len > max_beats) return error.TooManyBeats;
        if (scene.transitions.len > max_transitions) return error.TooManyTransitions;
        for (graph.scenes[0..i]) |prior| {
            if (std.mem.eql(u8, prior.id, scene.id)) return error.DuplicateScene;
        }
        for (scene.beats, 0..) |beat, b| {
            if (!validId(beat.id)) return error.InvalidId;
            for (scene.beats[0..b]) |prior| {
                if (std.mem.eql(u8, prior.id, beat.id)) return error.DuplicateBeat;
            }
        }
        for (scene.transitions) |transition| {
            if (!validId(transition.to)) return error.InvalidId;
            if (findScene(graph.scenes, transition.to) == null) return error.UnknownTarget;
            if (transition.require_flag) |flag| {
                if (!validId(flag)) return error.InvalidId;
            }
            if (transition.require_fact_key) |key| {
                if (!validId(key)) return error.InvalidId;
            }
        }
        for (scene.npcs) |npc| {
            if (!validId(npc)) return error.InvalidId;
        }
    }
}

test "validId accepts QQ-style identifiers" {
    try std.testing.expect(validId("u_123"));
    try std.testing.expect(validId("scene.gate"));
    try std.testing.expect(!validId(""));
    try std.testing.expect(!validId("bad id"));
}

test "validateGraph accepts a two-scene chain" {
    const graph: GraphDef = .{
        .start = "gate",
        .scenes = &.{
            .{
                .id = "gate",
                .title = "Gate",
                .beats = &.{.{ .id = "arrive", .prompt = "The gate is shut." }},
                .transitions = &.{.{ .to = "hall", .label = "enter", .require_flag = "key" }},
            },
            .{
                .id = "hall",
                .title = "Hall",
                .beats = &.{.{ .id = "look", .prompt = "Dust hangs in the hall." }},
            },
        },
    };
    try validateGraph(graph);
}

test "validateGraph rejects a missing start and dangling edge" {
    try std.testing.expectError(error.UnknownStart, validateGraph(.{
        .start = "missing",
        .scenes = &.{.{ .id = "gate", .title = "Gate" }},
    }));
    try std.testing.expectError(error.UnknownTarget, validateGraph(.{
        .start = "gate",
        .scenes = &.{.{
            .id = "gate",
            .title = "Gate",
            .transitions = &.{.{ .to = "void" }},
        }},
    }));
}
