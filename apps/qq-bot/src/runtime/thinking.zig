//! GM-only deliberation tree persisted as segmented-log events.
//!
//! Bounded sequence: observe -> tool_lookup -> adjudication_proposal ->
//! narration_plan. Completed nodes replay after restart. Deliberation never
//! enters group chat, player context, or exported biographies.
//! Stage names follow `packages/narrative-engine` deliberation.

const std = @import("std");
const Allocator = std.mem.Allocator;
const narrative_engine = @import("narrative_engine");

pub const max_nodes_per_round: u8 = narrative_engine.deliberation.max_nodes;

pub const Kind = enum {
    observe,
    tool_lookup,
    adjudication_proposal,
    narration_plan,
};

pub const Node = struct {
    turn_key: []u8,
    kind: Kind,
    text: []u8,
    complete: bool = true,
};

pub const Store = struct {
    allocator: Allocator,
    nodes: std.ArrayList(Node) = .empty,

    pub fn init(allocator: Allocator) Store {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *Store) void {
        for (self.nodes.items) |node| {
            self.allocator.free(node.turn_key);
            self.allocator.free(node.text);
        }
        self.nodes.deinit(self.allocator);
        self.* = undefined;
    }

    pub fn completed(self: *Store, turn_key: []const u8) ?[]const u8 {
        return self.completedKind(turn_key, .narration_plan) orelse self.completedKind(turn_key, .adjudication_proposal);
    }

    pub fn completedKind(self: *Store, turn_key: []const u8, kind: Kind) ?[]const u8 {
        var i = self.nodes.items.len;
        while (i > 0) {
            i -= 1;
            const node = self.nodes.items[i];
            if (node.complete and node.kind == kind and std.mem.eql(u8, node.turn_key, turn_key)) return node.text;
        }
        return null;
    }

    pub fn roundCount(self: *Store, turn_key: []const u8) u8 {
        var count: u8 = 0;
        for (self.nodes.items) |node| {
            if (std.mem.eql(u8, node.turn_key, turn_key)) count += 1;
        }
        return count;
    }

    pub fn record(self: *Store, turn_key: []const u8, text: []const u8) Allocator.Error!void {
        try self.recordKind(turn_key, .narration_plan, text);
    }

    pub fn recordKind(self: *Store, turn_key: []const u8, kind: Kind, text: []const u8) Allocator.Error!void {
        if (self.completedKind(turn_key, kind)) |_| return;
        if (self.roundCount(turn_key) >= max_nodes_per_round) return;
        try self.nodes.append(self.allocator, .{
            .turn_key = try self.allocator.dupe(u8, turn_key),
            .kind = kind,
            .text = try self.allocator.dupe(u8, text),
            .complete = true,
        });
    }

    pub fn encode(self: *Store, allocator: Allocator) Allocator.Error![]u8 {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(allocator);
        for (self.nodes.items) |node| {
            if (!node.complete) continue;
            try out.appendSlice(allocator, node.turn_key);
            try out.append(allocator, '\t');
            try out.appendSlice(allocator, @tagName(node.kind));
            try out.append(allocator, '\t');
            try out.appendSlice(allocator, node.text);
            try out.append(allocator, '\n');
        }
        return out.toOwnedSlice(allocator);
    }

    pub fn load(self: *Store, bytes: []const u8) Allocator.Error!void {
        var lines = std.mem.splitScalar(u8, bytes, '\n');
        while (lines.next()) |line| {
            var parts = std.mem.splitScalar(u8, line, '\t');
            const key = parts.next() orelse continue;
            const kind_name = parts.next() orelse continue;
            const text = parts.rest();
            const kind = std.meta.stringToEnum(Kind, kind_name) orelse .narration_plan;
            try self.recordKind(key, kind, if (text.len > 0) text else kind_name);
        }
    }
};

pub fn turnKey(allocator: Allocator, actor_key: []const u8, message_id: []const u8, kind: []const u8) Allocator.Error![]u8 {
    return std.fmt.allocPrint(allocator, "{s}|{s}|{s}", .{ actor_key, message_id, kind });
}

test "completed deliberation is reused by turn key" {
    var store = Store.init(std.testing.allocator);
    defer store.deinit();
    try store.record("c2c:u1|m1|chat", "hidden plan");
    try std.testing.expectEqualStrings("hidden plan", store.completed("c2c:u1|m1|chat").?);
    try std.testing.expect(store.completed("missing") == null);
}

test "deliberation stays within seven nodes" {
    var store = Store.init(std.testing.allocator);
    defer store.deinit();
    try store.recordKind("round", .observe, "seen");
    try store.recordKind("round", .tool_lookup, "lore");
    try store.recordKind("round", .adjudication_proposal, "ok");
    try store.recordKind("round", .narration_plan, "told");
    try std.testing.expect(store.roundCount("round") <= max_nodes_per_round);
}
