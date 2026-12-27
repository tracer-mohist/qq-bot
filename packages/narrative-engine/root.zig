//! Narrative engine public API.
//!
//! App and sim threads bind `Model` / `request_model` effects to DeepSeek.
//! This package performs no I/O and does not decide dice or stats.
//! Narrative state is separate from `BranchCursor` so a later interaction-tree
//! session model can plug in without changing the reducer.

const std = @import("std");

pub const dice = @import("src/world.zig");
pub const scene = @import("src/scene.zig");
pub const world = @import("src/world.zig");
pub const queue = @import("src/session.zig");
pub const session = @import("src/session.zig");
pub const prompt = @import("src/prompt.zig");
pub const action = @import("src/action.zig");
pub const snapshot = @import("src/snapshot.zig");
pub const tool_tree = @import("tool_tree.zig");
pub const deliberation = @import("deliberation.zig");

pub const Session = session.Session;
pub const NarrativeState = session.NarrativeState;
pub const BranchCursor = session.BranchCursor;
pub const Command = session.Command;
pub const Event = session.Event;
pub const Effect = session.Effect;
pub const Clock = session.Clock;
pub const Rng = session.Rng;
pub const Resolution = session.Resolution;
pub const ModelKind = session.ModelKind;
pub const ModelRequest = session.ModelRequest;
pub const Audience = world.Audience;
pub const GraphDef = scene.GraphDef;
pub const Channel = queue.Channel;
pub const package_name = "narrative-engine";

pub const ModelError = error{ Failed, Timeout };

pub const Model = struct {
    ptr: *anyopaque,
    complete_fn: *const fn (*anyopaque, std.mem.Allocator, ModelRequest) ModelError![]u8,

    pub fn complete(self: Model, gpa: std.mem.Allocator, request: ModelRequest) ModelError![]u8 {
        return self.complete_fn(self.ptr, gpa, request);
    }
};

pub fn apply(value: *Session, command: Command, clock: Clock, rng: Rng) session.SessionError!session.ApplyOutcome {
    return value.apply(command, clock, rng);
}

pub fn assemble(value: *const Session, kind: ModelKind, gpa: std.mem.Allocator) ![]u8 {
    return prompt.allocFor(value, kind, gpa);
}

pub fn assembleAudience(value: *const Session, audience: Audience, gpa: std.mem.Allocator) ![]u8 {
    return prompt.allocAudience(value, audience, gpa);
}

pub fn fallbackNarration(value: *const Session, gpa: std.mem.Allocator) ![]u8 {
    return prompt.fallbackNarration(value, gpa);
}

pub const Biography = struct {
    id: []const u8,
    name: []const u8,
    biography: []const u8,
};

pub fn exportBiography(value: *const Session, player_id: []const u8, gpa: std.mem.Allocator) ![]u8 {
    const player = value.narrative.queue.find(player_id) orelse return error.UnknownPlayer;
    const bio: Biography = .{ .id = player.id, .name = player.name, .biography = player.biography };
    return std.json.Stringify.valueAlloc(gpa, bio, .{});
}

pub fn saveJson(value: *const Session, gpa: std.mem.Allocator) ![]u8 {
    return snapshot.saveJson(value, gpa);
}

pub fn saveZon(value: *const Session, gpa: std.mem.Allocator) ![]u8 {
    return snapshot.saveZon(value, gpa);
}

pub fn loadJson(gpa: std.mem.Allocator, bytes: []const u8) !Session {
    return snapshot.loadJson(gpa, bytes);
}

pub fn loadZon(gpa: std.mem.Allocator, bytes: []const u8) !Session {
    return snapshot.loadZon(gpa, bytes);
}

/// Codec seam required by the durable execution contract.
pub fn load(gpa: std.mem.Allocator, bytes: []const u8) !Session {
    const trimmed = std.mem.trim(u8, bytes, " \t\r\n");
    if (trimmed.len > 0 and trimmed[0] == '.') return snapshot.loadZon(gpa, bytes);
    return snapshot.loadJson(gpa, bytes);
}

pub fn encode(value: *const Session, gpa: std.mem.Allocator) ![]u8 {
    return snapshot.saveJson(value, gpa);
}

pub fn decide(value: *const Session, command: Command, clock: Clock) session.SessionError!session.Decision {
    return value.decide(command, clock);
}

pub fn applyEvent(value: *Session, event: session.Event) session.SessionError!void {
    return value.applyEvent(event);
}

pub fn replay(value: *Session, events: []const session.Event) session.SessionError!void {
    return value.replay(events);
}

pub fn applyCommitted(value: *Session, events: []const session.Event) !void {
    return value.replay(events);
}

pub const ModelMessage = struct {
    role: enum { system, user },
    content: []const u8,
};

pub fn modelContext(value: *const Session, kind: ModelKind, gpa: std.mem.Allocator) ![]ModelMessage {
    return modelMessages(value, switch (kind) {
        .interpret, .narrate => .gm,
        .npc => .npc,
    }, gpa);
}

/// Projection seam equivalent to SessionStore.modelMessages() for table context.
pub fn modelMessages(value: *const Session, audience: Audience, gpa: std.mem.Allocator) ![]ModelMessage {
    const content = try prompt.allocAudience(value, audience, gpa);
    errdefer gpa.free(content);
    const summary = try prompt.summarizePath(value, audience, gpa);
    errdefer gpa.free(summary);
    const messages = try gpa.alloc(ModelMessage, 2);
    messages[0] = .{ .role = .system, .content = content };
    messages[1] = .{ .role = .user, .content = summary };
    return messages;
}

pub fn freeModelContext(gpa: std.mem.Allocator, messages: []ModelMessage) void {
    for (messages) |message| gpa.free(message.content);
    gpa.free(messages);
}

test {
    _ = scene;
    _ = world;
    _ = session;
    _ = prompt;
    _ = action;
    _ = snapshot;
    _ = tool_tree;
    _ = deliberation;
}

test "package root is named" {
    try std.testing.expectEqualStrings("narrative-engine", package_name);
}

fn testRng(ptr: *anyopaque) u64 {
    const seed: *u64 = @ptrCast(@alignCast(ptr));
    seed.* +%= 1;
    return seed.*;
}

test "round interpret, commit, persist, then narrate or fall back" {
    const gpa = std.testing.allocator;
    var seed: u64 = 3;
    const rng: Rng = .{ .ptr = &seed, .next_u64 = testRng };
    var value = try Session.init(gpa, .{
        .graph = session.sampleGraph(),
        .channel = .c2c,
        .players = &.{.{ .id = "u1", .name = "Ada", .biography = "scout" }},
        .seed = 1,
    });
    defer value.deinit();

    var opened = try apply(&value, .begin_collection, .{ .now_ms = 0 }, rng);
    defer opened.deinit(gpa);
    var submitted = try apply(&value, .{ .submit_action = .{ .actor = "u1", .text = "inspect lock" } }, .{ .now_ms = 5 }, rng);
    defer submitted.deinit(gpa);
    try std.testing.expect(submitted.effects.items[submitted.effects.items.len - 1] == .request_model);

    var interpreted = try apply(&value, .{ .model_result = .{
        .kind = .interpret,
        .text = @embedFile("fixtures/interpret_ok.json"),
    } }, .{ .now_ms = 6 }, rng);
    defer interpreted.deinit(gpa);

    var committed = try apply(&value, .{ .commit_resolution = .{
        .flags = &.{.{ .id = "unlocked", .value = true }},
        .scene = "hall",
    } }, .{ .now_ms = 7 }, rng);
    defer committed.deinit(gpa);
    try std.testing.expect(value.narrative.committed);
    try std.testing.expectEqual(@as(usize, 0), value.narrative.rolls.items.len);
    try std.testing.expect(value.narrative.world.statValue("u1", "hp") == null);

    var persisted = try apply(&value, .persist_marked, .{ .now_ms = 8 }, rng);
    defer persisted.deinit(gpa);
    try std.testing.expect(persisted.effects.items[0] == .request_model);

    var failed = try apply(&value, .{ .model_failed = .narrate }, .{ .now_ms = 9 }, rng);
    defer failed.deinit(gpa);
    try std.testing.expect(std.mem.indexOf(u8, value.narrative.narration.items, "Hall") != null);

    const bio = try exportBiography(&value, "u1", gpa);
    defer gpa.free(bio);
    try std.testing.expect(std.mem.indexOf(u8, bio, "scout") != null);

    const encoded = try encode(&value, gpa);
    defer gpa.free(encoded);
    var decoded = try load(gpa, encoded);
    defer decoded.deinit();
    try std.testing.expectEqualStrings("hall", decoded.currentScene().id);

    const messages = try modelContext(&value, .narrate, gpa);
    defer freeModelContext(gpa, messages);
    try std.testing.expect(messages[0].content.len > 0);
}
