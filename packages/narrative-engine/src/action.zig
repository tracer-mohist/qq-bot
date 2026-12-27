//! Strict structured model-output validation.
//!
//! Interpret output may propose intents and check requests. It must not include
//! dice totals or stat values. Narration output is text only.

const std = @import("std");
const dice = @import("world.zig");
const session_mod = @import("session.zig");

const InterpretEnvelope = struct {
    proposals: []const InterpretProposal = &.{},
};

const InterpretProposal = struct {
    actor: []const u8,
    intent: []const u8,
    target: []const u8 = "",
    check: []const u8 = "",
    total: ?i32 = null,
    hp: ?i32 = null,
    stat: ?[]const u8 = null,
    delta: ?i32 = null,
};

const NarrationEnvelope = struct {
    public: []const u8,
    private: []const PrivateLine = &.{},
};

const PrivateLine = struct {
    player: []const u8,
    text: []const u8,
};

pub const ActionError = error{
    InvalidJson,
    InvalidModelOutput,
    UnknownActor,
    InvalidExpr,
    OutOfMemory,
};

pub fn parseInterpret(session: *session_mod.Session, text: []const u8) ActionError!void {
    const json_slice = extractJsonObject(text) orelse return error.InvalidJson;
    var parsed = std.json.parseFromSlice(InterpretEnvelope, session.gpa, json_slice, .{
        .ignore_unknown_fields = false,
        .allocate = .alloc_always,
    }) catch return error.InvalidJson;
    defer parsed.deinit();
    if (parsed.value.proposals.len == 0 or parsed.value.proposals.len > session_mod.max_proposals) {
        return error.InvalidModelOutput;
    }
    session.clearProposals();
    errdefer session.clearProposals();
    for (parsed.value.proposals) |proposal| {
        if (proposal.total != null or proposal.hp != null or proposal.stat != null or proposal.delta != null) {
            return error.InvalidModelOutput;
        }
        if (!session.narrative.queue.contains(proposal.actor)) return error.UnknownActor;
        if (proposal.intent.len == 0 or proposal.intent.len > 32) return error.InvalidModelOutput;
        if (proposal.check.len > 0) {
            _ = dice.parseExpr(proposal.check) catch return error.InvalidExpr;
        }
        try session.narrative.proposals.append(session.gpa, .{
            .actor = try session.gpa.dupe(u8, proposal.actor),
            .intent = try session.gpa.dupe(u8, proposal.intent),
            .target = try session.gpa.dupe(u8, proposal.target),
            .check = try session.gpa.dupe(u8, proposal.check),
        });
    }
}

pub fn parseNarration(gpa: std.mem.Allocator, text: []const u8) ActionError![]u8 {
    const json_slice = extractJsonObject(text) orelse return error.InvalidJson;
    var parsed = std.json.parseFromSlice(NarrationEnvelope, gpa, json_slice, .{
        .ignore_unknown_fields = false,
        .allocate = .alloc_always,
    }) catch return error.InvalidJson;
    defer parsed.deinit();
    if (parsed.value.public.len == 0 or parsed.value.public.len > 400) return error.InvalidModelOutput;
    for (parsed.value.public) |c| {
        if (c < 0x20) return error.InvalidModelOutput;
    }
    return gpa.dupe(u8, parsed.value.public);
}

pub fn extractJsonObject(text: []const u8) ?[]const u8 {
    const start = std.mem.indexOfScalar(u8, text, '{') orelse return null;
    const end = std.mem.lastIndexOfScalar(u8, text, '}') orelse return null;
    if (end < start) return null;
    return text[start .. end + 1];
}

test "interpret fixture accepts typed proposals" {
    const gpa = std.testing.allocator;
    var session = try session_mod.Session.init(gpa, .{
        .graph = session_mod.sampleGraph(),
        .channel = .c2c,
        .players = &.{.{ .id = "u1", .name = "Ada" }},
    });
    defer session.deinit();
    try parseInterpret(&session, @embedFile("../fixtures/interpret_ok.json"));
    try std.testing.expectEqual(@as(usize, 1), session.narrative.proposals.items.len);
    try std.testing.expectEqualStrings("inspect", session.narrative.proposals.items[0].intent);
}

test "interpret fixture rejects model-decided dice totals" {
    const gpa = std.testing.allocator;
    var session = try session_mod.Session.init(gpa, .{
        .graph = session_mod.sampleGraph(),
        .channel = .c2c,
        .players = &.{.{ .id = "u1", .name = "Ada" }},
    });
    defer session.deinit();
    try std.testing.expectError(error.InvalidModelOutput, parseInterpret(&session, @embedFile("../fixtures/interpret_decides_dice.json")));
}

test "narration fixture returns public text" {
    const text = try parseNarration(std.testing.allocator, @embedFile("../fixtures/narration_ok.json"));
    defer std.testing.allocator.free(text);
    try std.testing.expect(std.mem.indexOf(u8, text, "gate") != null);
}
