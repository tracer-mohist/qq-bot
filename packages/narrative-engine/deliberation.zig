//! Bounded GM deliberation.
//!
//! Flow: observe -> tool_lookup -> adjudication_proposal -> narration_plan.
//! Budget caps apply. On failure, emit a deterministic template plan.
//! Visibility is GM-internal only. Completed nodes persist as events.

const std = @import("std");
const session_mod = @import("src/session.zig");
const tool_tree = @import("tool_tree.zig");
const prompt = @import("src/prompt.zig");
const action = @import("src/action.zig");

pub const max_nodes: u8 = 7;
pub const max_lookups: u8 = 3;
pub const max_model_calls: u8 = 2;

pub const Stage = enum {
    observe,
    tool_lookup,
    adjudication_proposal,
    narration_plan,
    complete,
    fallback,
};

pub const Node = struct {
    stage: Stage,
    text: []u8,
};

pub const Trace = struct {
    nodes: std.ArrayList(Node) = .empty,
    lookups: u8 = 0,
    model_calls: u8 = 0,
    used_fallback: bool = false,

    pub fn deinit(self: *Trace, gpa: std.mem.Allocator) void {
        for (self.nodes.items) |node| gpa.free(node.text);
        self.nodes.deinit(gpa);
        self.* = .{};
    }
};

pub const DeliberationError = error{
    BudgetExceeded,
    InvalidStage,
    OutOfMemory,
} || tool_tree.ToolError || session_mod.SessionError;

pub const PersistEvent = struct {
    stage: Stage,
    text: []const u8,
    fallback: bool,
};

pub const ModelOutcome = union(enum) {
    recorded: []const u8,
    failed,
    invalid: []const u8,
};

pub fn run(
    session: *const session_mod.Session,
    gpa: std.mem.Allocator,
    lookup_args: ?tool_tree.Args,
) DeliberationError!Trace {
    return runWithModel(session, gpa, lookup_args, null);
}

pub fn runWithModel(
    session: *const session_mod.Session,
    gpa: std.mem.Allocator,
    lookup_args: ?tool_tree.Args,
    outcome: ?ModelOutcome,
) DeliberationError!Trace {
    var trace: Trace = .{};
    errdefer trace.deinit(gpa);

    const observed = observe(session, gpa) catch {
        try fallback(session, gpa, &trace);
        return trace;
    };
    appendNode(&trace, gpa, .observe, observed) catch {
        try fallback(session, gpa, &trace);
        return trace;
    };

    if (lookup_args) |args| {
        if (trace.lookups >= max_lookups) {
            try fallback(session, gpa, &trace);
            return trace;
        }
        const result = tool_tree.lookup(session, args) catch {
            try fallback(session, gpa, &trace);
            return trace;
        };
        trace.lookups += 1;
        const text = std.fmt.allocPrint(gpa, "{s}:{s}", .{ toolName(result.tool), result.text }) catch {
            try fallback(session, gpa, &trace);
            return trace;
        };
        appendNode(&trace, gpa, .tool_lookup, text) catch {
            try fallback(session, gpa, &trace);
            return trace;
        };
    }

    const proposal = gpa.dupe(u8, "await-trpg-core") catch {
        try fallback(session, gpa, &trace);
        return trace;
    };
    appendNode(&trace, gpa, .adjudication_proposal, proposal) catch {
        try fallback(session, gpa, &trace);
        return trace;
    };

    const plan = planNarration(session, gpa, outcome, &trace) catch {
        try fallback(session, gpa, &trace);
        return trace;
    };
    appendNode(&trace, gpa, .narration_plan, plan) catch {
        try fallback(session, gpa, &trace);
        return trace;
    };

    const done = gpa.dupe(u8, "gm-internal") catch {
        try fallback(session, gpa, &trace);
        return trace;
    };
    appendNode(&trace, gpa, .complete, done) catch {
        try fallback(session, gpa, &trace);
        return trace;
    };
    if (trace.nodes.items.len > max_nodes) {
        try fallback(session, gpa, &trace);
    }
    return trace;
}

pub fn persistEvents(trace: *const Trace, gpa: std.mem.Allocator) ![]PersistEvent {
    const events = try gpa.alloc(PersistEvent, trace.nodes.items.len);
    for (trace.nodes.items, 0..) |node, i| {
        events[i] = .{
            .stage = node.stage,
            .text = node.text,
            .fallback = trace.used_fallback,
        };
    }
    return events;
}

/// Restart uses a recorded narration plan and skips a second model call.
pub fn needsNarrationCall(events: []const PersistEvent) bool {
    return recordedNarration(events) == null;
}

pub fn recordedNarration(events: []const PersistEvent) ?[]const u8 {
    var found: ?[]const u8 = null;
    for (events) |event| {
        switch (event.stage) {
            .narration_plan, .fallback => found = event.text,
            else => {},
        }
    }
    return found;
}

fn planNarration(
    session: *const session_mod.Session,
    gpa: std.mem.Allocator,
    outcome: ?ModelOutcome,
    trace: *Trace,
) ![]u8 {
    const value = outcome orelse return prompt.fallbackNarration(session, gpa);
    if (trace.model_calls >= max_model_calls) {
        trace.used_fallback = true;
        return prompt.fallbackNarration(session, gpa);
    }
    trace.model_calls += 1;
    return switch (value) {
        .failed => blk: {
            trace.used_fallback = true;
            break :blk try prompt.fallbackNarration(session, gpa);
        },
        .invalid, .recorded => |text| action.parseNarration(gpa, text) catch blk: {
            trace.used_fallback = true;
            break :blk try prompt.fallbackNarration(session, gpa);
        },
    };
}

fn observe(session: *const session_mod.Session, gpa: std.mem.Allocator) ![]u8 {
    return prompt.allocAudience(session, .gm, gpa);
}

fn fallback(session: *const session_mod.Session, gpa: std.mem.Allocator, trace: *Trace) !void {
    trace.used_fallback = true;
    if (trace.nodes.items.len >= max_nodes) {
        const last = trace.nodes.pop() orelse return;
        gpa.free(last.text);
    }
    const text = try prompt.fallbackNarration(session, gpa);
    try appendNode(trace, gpa, .fallback, text);
}

fn appendNode(trace: *Trace, gpa: std.mem.Allocator, stage: Stage, text: []u8) !void {
    errdefer gpa.free(text);
    if (trace.nodes.items.len >= max_nodes) return error.BudgetExceeded;
    try trace.nodes.append(gpa, .{ .stage = stage, .text = text });
}

fn toolName(id: tool_tree.ToolId) []const u8 {
    return switch (id) {
        .world => |leaf| switch (leaf) {
            .location => "world/location",
            .npc => "world/npc",
            .lore => "world/lore",
        },
        .rules => |leaf| switch (leaf) {
            .dice => "rules/dice",
            .check => "rules/check",
            .status => "rules/status",
        },
        .session => |leaf| switch (leaf) {
            .task => "session/task",
            .crisis => "session/crisis",
        },
    };
}

test "deliberation stays GM-internal and falls back without committing" {
    const gpa = std.testing.allocator;
    var session = try session_mod.Session.init(gpa, .{
        .graph = session_mod.sampleGraph(),
        .channel = .c2c,
        .players = &.{.{ .id = "u1", .name = "Ada", .biography = "scout" }},
    });
    defer session.deinit();
    var trace = try run(&session, gpa, .{ .world = .{ .location = .{ .id = "gate" } } });
    defer trace.deinit(gpa);
    try std.testing.expect(trace.nodes.items.len >= 4);
    try std.testing.expectEqual(Stage.complete, trace.nodes.items[trace.nodes.items.len - 1].stage);
    try std.testing.expectEqual(session_mod.Phase.lobby, session.phase());

    const events = try persistEvents(&trace, gpa);
    defer gpa.free(events);
    try std.testing.expect(events.len == trace.nodes.items.len);
    try std.testing.expect(!needsNarrationCall(events));
    try std.testing.expect(recordedNarration(events) != null);

    var failed = try run(&session, gpa, .{ .rules = .{ .dice = .{ .expr = "nope" } } });
    defer failed.deinit(gpa);
    try std.testing.expect(failed.used_fallback);

    var call_failed = try runWithModel(&session, gpa, null, .failed);
    defer call_failed.deinit(gpa);
    try std.testing.expect(call_failed.used_fallback);

    var invalid = try runWithModel(&session, gpa, null, .{ .invalid = "not-json" });
    defer invalid.deinit(gpa);
    try std.testing.expect(invalid.used_fallback);

    var recorded = try runWithModel(&session, gpa, null, .{
        .recorded = @embedFile("fixtures/narration_ok.json"),
    });
    defer recorded.deinit(gpa);
    try std.testing.expect(!recorded.used_fallback);
    const recorded_events = try persistEvents(&recorded, gpa);
    defer gpa.free(recorded_events);
    try std.testing.expectEqualStrings("The gate lock yields.", recordedNarration(recorded_events).?);
    try std.testing.expect(!needsNarrationCall(recorded_events));

    const group = try prompt.allocAudience(&session, .group, gpa);
    defer gpa.free(group);
    try std.testing.expect(std.mem.indexOf(u8, group, "gm-internal") == null);
    try std.testing.expect(std.mem.indexOf(u8, group, "await-trpg-core") == null);

    const player = try prompt.allocAudience(&session, .{ .player = "u1" }, gpa);
    defer gpa.free(player);
    try std.testing.expect(std.mem.indexOf(u8, player, "gm-internal") == null);

    const bio = try std.json.Stringify.valueAlloc(gpa, .{
        .id = "u1",
        .name = "Ada",
        .biography = "scout",
    }, .{});
    defer gpa.free(bio);
    try std.testing.expect(std.mem.indexOf(u8, bio, "gm-internal") == null);
}
