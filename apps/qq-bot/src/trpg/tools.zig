//! Local tool-tree adapter for the intended `packages/narrative-engine` API.
//!
//! Tools register at startup. Lookups are replay-safe. State proposals become
//! intents for `trpg-core` decide plus apply. Tools never send QQ messages.

const std = @import("std");
const Allocator = std.mem.Allocator;
const decide_mod = @import("decide.zig");
const aggregate = @import("aggregate.zig");
const clock_mod = @import("../runtime/clock.zig");

pub const max_children: u8 = 7;

pub const Node = struct {
    path: []const u8,
    children: []const []const u8,
};

pub const catalog = [_]Node{
    .{ .path = "world", .children = &.{ "location", "npc", "lore" } },
    .{ .path = "rules", .children = &.{ "dice", "check", "status" } },
    .{ .path = "session", .children = &.{ "task", "crisis" } },
};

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
    for (catalog) |node| {
        if (std.mem.eql(u8, node.path, path)) return @intCast(node.children.len);
    }
    return 0;
}

pub fn validateCatalog() bool {
    if (catalog.len > max_children) return false;
    for (catalog) |node| {
        if (node.children.len > max_children) return false;
    }
    return true;
}

pub fn lookup(store: *Store, path: []const u8, scenario_text: []const u8) Allocator.Error![]const u8 {
    if (store.recordedLookup(path)) |recorded| return recorded;
    const result = if (std.mem.eql(u8, path, "world/lore")) scenario_text else path;
    try store.recordLookup(path, result);
    return store.recordedLookup(path).?;
}

pub fn proposeDice(
    store: *Store,
    game: ?*aggregate.Game,
    expr: []const u8,
    clock: clock_mod.Clock,
    rng: *std.Random.DefaultPrng,
) Allocator.Error!decide_mod.Decision {
    try store.recordIntent(expr);
    return decide_mod.decide(game, .{ .roll = expr }, clock, rng, 80);
}

test "tool tree respects the seven-child cap" {
    try std.testing.expect(validateCatalog());
    try std.testing.expect(childCount("world") <= max_children);
}

test "lookup replay returns the recorded result" {
    var store = Store.init(std.testing.allocator);
    defer store.deinit();
    const first = try lookup(&store, "world/lore", "lantern lore");
    const second = try lookup(&store, "world/lore", "changed");
    try std.testing.expectEqualStrings(first, second);
    try std.testing.expectEqualStrings("lantern lore", second);
}
