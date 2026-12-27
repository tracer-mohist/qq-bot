//! GM and NPC context assembly with per-audience visibility filtering.

const std = @import("std");
const session_mod = @import("session.zig");
const world_mod = @import("world.zig");

pub fn writeFor(session: *const session_mod.Session, kind: session_mod.ModelKind, writer: *std.Io.Writer) std.Io.Writer.Error!void {
    const audience: world_mod.Audience = switch (kind) {
        .interpret, .narrate => .gm,
        .npc => .npc,
    };
    try writeAudience(session, audience, writer);
    try writer.print("call:{s}\n", .{@tagName(kind)});
}

pub fn writeAudience(session: *const session_mod.Session, audience: world_mod.Audience, writer: *std.Io.Writer) std.Io.Writer.Error!void {
    const current = session.currentScene();
    try writer.print("scene:{s} beat:{d}/{d} turn:{d} phase:{s} ch:{s}\n", .{
        current.id,
        session.narrative.beat_index + 1,
        @max(current.beats.len, 1),
        session.narrative.turn,
        @tagName(session.narrative.phase),
        @tagName(session.channel),
    });
    try writer.print("title:{s}\n", .{current.title});
    if (current.summary.len > 0) try writer.print("sum:{s}\n", .{current.summary});
    if (session.currentBeat()) |beat| try writer.print("cue:{s}\n", .{beat.prompt});

    try writer.writeAll("clocks:");
    if (session.narrative.world.clocks.items.len == 0) {
        try writer.writeAll("-");
    } else {
        for (session.narrative.world.clocks.items, 0..) |clock, i| {
            if (i > 0) try writer.writeAll(",");
            try writer.print("{s}={d}/{d}", .{ clock.id, clock.value, clock.max });
        }
    }

    try writer.writeAll("\nflags:");
    var flag_written = false;
    for (session.narrative.world.flags.items) |flag| {
        if (!flag.value) continue;
        if (!world_mod.visibleTo(flag.visibility, flag.owner, audience)) continue;
        if (flag_written) try writer.writeAll(",");
        try writer.writeAll(flag.id);
        flag_written = true;
    }
    if (!flag_written) try writer.writeAll("-");

    try writer.writeAll("\nfacts:");
    var fact_written = false;
    for (session.narrative.world.facts.items) |fact| {
        if (!world_mod.visibleTo(fact.visibility, fact.owner, audience)) continue;
        if (fact_written) try writer.writeAll(",");
        try writer.print("{s}={s}", .{ fact.key, fact.value });
        fact_written = true;
    }
    if (!fact_written) try writer.writeAll("-");

    try writer.writeAll("\nstats:");
    if (audience == .gm or audience == .player) {
        if (session.narrative.world.stats.items.len == 0) {
            try writer.writeAll("-");
        } else {
            var stat_written = false;
            for (session.narrative.world.stats.items) |stat| {
                if (audience == .player) {
                    const id = audience.player;
                    if (!std.mem.eql(u8, stat.actor, id)) continue;
                }
                if (stat_written) try writer.writeAll(",");
                try writer.print("{s}.{s}={d}", .{ stat.actor, stat.name, stat.value });
                stat_written = true;
            }
            if (!stat_written) try writer.writeAll("-");
        }
    } else {
        try writer.writeAll("-");
    }

    try writer.writeAll("\nqueue:");
    for (session.narrative.queue.players.items, 0..) |player, i| {
        if (i > 0) try writer.writeAll(">");
        try writer.writeAll(player.id);
    }

    try writer.writeAll("\nactions:");
    if (session.narrative.actions.items.len == 0) {
        try writer.writeAll("-");
    } else {
        for (session.narrative.actions.items, 0..) |action, i| {
            if (i > 0) try writer.writeAll(",");
            try writer.print("{s}=\"{s}\"", .{ action.actor, action.text });
        }
    }

    try writer.writeAll("\nnpcs:");
    if (current.npcs.len == 0) {
        try writer.writeAll("-");
    } else {
        for (current.npcs, 0..) |npc, i| {
            if (i > 0) try writer.writeAll(",");
            try writer.writeAll(npc);
        }
    }
    try writer.writeAll("\npath:");
    var path_written = false;
    for (session.activePath()) |entry| {
        if (!world_mod.pathVisibleTo(entry.visibility, entry.owner, audience)) continue;
        if (path_written) try writer.writeAll("|");
        try writer.writeAll(entry.text);
        path_written = true;
    }
    if (!path_written) try writer.writeAll("-");
    try writer.writeAll("\n");
}

pub fn summarizePath(session: *const session_mod.Session, audience: world_mod.Audience, gpa: std.mem.Allocator) ![]u8 {
    var allocating = std.Io.Writer.Allocating.init(gpa);
    errdefer allocating.deinit();
    var written = false;
    for (session.activePath()) |entry| {
        if (!world_mod.pathVisibleTo(entry.visibility, entry.owner, audience)) continue;
        if (written) try allocating.writer.writeAll(" / ");
        try allocating.writer.writeAll(entry.text);
        written = true;
    }
    if (!written) try allocating.writer.writeAll("-");
    return allocating.toOwnedSlice();
}

pub fn allocFor(session: *const session_mod.Session, kind: session_mod.ModelKind, gpa: std.mem.Allocator) ![]u8 {
    var allocating = std.Io.Writer.Allocating.init(gpa);
    errdefer allocating.deinit();
    try writeFor(session, kind, &allocating.writer);
    return allocating.toOwnedSlice();
}

pub fn allocAudience(session: *const session_mod.Session, audience: world_mod.Audience, gpa: std.mem.Allocator) ![]u8 {
    var allocating = std.Io.Writer.Allocating.init(gpa);
    errdefer allocating.deinit();
    try writeAudience(session, audience, &allocating.writer);
    return allocating.toOwnedSlice();
}

pub fn fallbackNarration(session: *const session_mod.Session, gpa: std.mem.Allocator) ![]u8 {
    const current = session.currentScene();
    if (session.currentBeat()) |beat| {
        return std.fmt.allocPrint(gpa, "{s}: {s}", .{ current.title, beat.prompt });
    }
    return std.fmt.allocPrint(gpa, "{s}.", .{current.title});
}

pub fn write(session: *const session_mod.Session, writer: *std.Io.Writer) std.Io.Writer.Error!void {
    try writeFor(session, .interpret, writer);
}

pub fn alloc(session: *const session_mod.Session, gpa: std.mem.Allocator) ![]u8 {
    return allocFor(session, .interpret, gpa);
}

test "hidden facts stay out of group, NPC, biography, and log views" {
    const gpa = std.testing.allocator;
    var session = try session_mod.Session.init(gpa, .{
        .graph = session_mod.sampleGraph(),
        .channel = .group,
        .players = &.{
            .{ .id = "u1", .name = "Ada" },
            .{ .id = "u2", .name = "Bea" },
        },
    });
    defer session.deinit();
    try session.narrative.world.setFactVis(gpa, "secret", "cellar", .hidden, null);
    try session.narrative.world.setFact(gpa, "rumor", "gate");

    const gm = try allocFor(&session, .interpret, gpa);
    defer gpa.free(gm);
    try std.testing.expect(std.mem.indexOf(u8, gm, "secret=cellar") != null);

    const group = try allocAudience(&session, .group, gpa);
    defer gpa.free(group);
    try std.testing.expect(std.mem.indexOf(u8, group, "secret=cellar") == null);
    try std.testing.expect(std.mem.indexOf(u8, group, "rumor=gate") != null);

    const npc = try allocFor(&session, .npc, gpa);
    defer gpa.free(npc);
    try std.testing.expect(std.mem.indexOf(u8, npc, "secret=cellar") == null);

    const log = try allocAudience(&session, .log, gpa);
    defer gpa.free(log);
    try std.testing.expect(std.mem.indexOf(u8, log, "secret=cellar") == null);

    try session.appendPath(.gm, null, "gm-only note");
    try session.appendPath(.player, "u1", "ada private");
    try session.appendPath(.public, null, "table talk");
    const player = try summarizePath(&session, .{ .player = "u2" }, gpa);
    defer gpa.free(player);
    try std.testing.expect(std.mem.indexOf(u8, player, "table talk") != null);
    try std.testing.expect(std.mem.indexOf(u8, player, "gm-only note") == null);
    try std.testing.expect(std.mem.indexOf(u8, player, "ada private") == null);
}

test "fallback narration is deterministic" {
    const gpa = std.testing.allocator;
    var session = try session_mod.Session.init(gpa, .{
        .graph = session_mod.sampleGraph(),
        .channel = .c2c,
        .players = &.{.{ .id = "u1", .name = "Ada" }},
    });
    defer session.deinit();
    const text = try fallbackNarration(&session, gpa);
    defer gpa.free(text);
    try std.testing.expectEqualStrings("Gate: Ask how they approach the gate.", text);
}
