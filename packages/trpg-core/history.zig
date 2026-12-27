//! Append-only interaction history.
//!
//! Each node stores only `parent_id` plus the delta entries added at that
//! step. The full message list is never copied onto a node. Viewing a path
//! is read-only. Forking is allowed only from a checkpoint.

const std = @import("std");

pub const Visibility = enum {
    public,
    player,
    gm,
};

pub const Entry = struct {
    visibility: Visibility,
    player_id: []const u8 = "",
    text: []const u8,
};

pub const Node = struct {
    id: u32,
    parent_id: ?u32,
    entries: []const Entry,
    checkpoint: bool,
};

pub const Error = error{
    UnknownNode,
    NotCheckpoint,
    EmptyDelta,
    InvalidVisibility,
    MergeForbidden,
    ConfirmationRequired,
    HostRequired,
} || std.mem.Allocator.Error;

pub const Tree = struct {
    allocator: std.mem.Allocator,
    nodes: std.ArrayList(Node) = .empty,
    owned_entries: std.ArrayList([]Entry) = .empty,
    owned_text: std.ArrayList([]u8) = .empty,
    head_id: ?u32 = null,
    paused: bool = false,

    pub fn init(allocator: std.mem.Allocator) Tree {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *Tree) void {
        for (self.owned_entries.items) |entries| self.allocator.free(entries);
        for (self.owned_text.items) |text| self.allocator.free(text);
        self.owned_entries.deinit(self.allocator);
        self.owned_text.deinit(self.allocator);
        self.nodes.deinit(self.allocator);
    }

    pub fn nodeCount(self: Tree) usize {
        return self.nodes.items.len;
    }

    pub fn get(self: Tree, id: u32) Error!Node {
        if (id >= self.nodes.items.len) return error.UnknownNode;
        return self.nodes.items[id];
    }

    /// Append an immutable node that stores only the new delta entries.
    pub fn append(
        self: *Tree,
        parent_id: ?u32,
        delta: []const Entry,
        checkpoint: bool,
    ) Error!u32 {
        if (delta.len == 0 and !checkpoint) return error.EmptyDelta;
        if (parent_id) |parent| {
            if (parent >= self.nodes.items.len) return error.UnknownNode;
        }
        for (delta) |entry| {
            if (entry.visibility == .player and entry.player_id.len == 0) return error.InvalidVisibility;
            if (entry.text.len == 0) return error.EmptyDelta;
        }

        const stored = try self.allocator.alloc(Entry, delta.len);
        errdefer self.allocator.free(stored);
        for (delta, 0..) |entry, index| {
            stored[index] = .{
                .visibility = entry.visibility,
                .player_id = if (entry.player_id.len == 0) "" else try self.own(entry.player_id),
                .text = try self.own(entry.text),
            };
        }
        try self.owned_entries.append(self.allocator, stored);

        const id: u32 = @intCast(self.nodes.items.len);
        try self.nodes.append(self.allocator, .{
            .id = id,
            .parent_id = parent_id,
            .entries = stored,
            .checkpoint = checkpoint,
        });
        self.head_id = id;
        return id;
    }

    pub fn markCheckpoint(self: *Tree, id: u32) Error!void {
        if (id >= self.nodes.items.len) return error.UnknownNode;
        self.nodes.items[id].checkpoint = true;
    }

    /// Reconstruct the active path by walking parent_id. Caller owns the slice.
    pub fn viewPath(self: Tree, allocator: std.mem.Allocator, node_id: u32) Error![]Entry {
        if (node_id >= self.nodes.items.len) return error.UnknownNode;
        var chain: std.ArrayList(u32) = .empty;
        defer chain.deinit(allocator);

        var current: ?u32 = node_id;
        while (current) |id| {
            try chain.append(allocator, id);
            current = self.nodes.items[id].parent_id;
        }

        var total: usize = 0;
        var i = chain.items.len;
        while (i > 0) {
            i -= 1;
            total += self.nodes.items[chain.items[i]].entries.len;
        }

        const out = try allocator.alloc(Entry, total);
        var offset: usize = 0;
        i = chain.items.len;
        while (i > 0) {
            i -= 1;
            const entries = self.nodes.items[chain.items[i]].entries;
            @memcpy(out[offset .. offset + entries.len], entries);
            offset += entries.len;
        }
        return out;
    }

    pub fn viewHead(self: Tree, allocator: std.mem.Allocator) Error![]Entry {
        const head = self.head_id orelse return error.UnknownNode;
        return self.viewPath(allocator, head);
    }

    /// Start a new branch from a checkpoint. Existing nodes stay immutable.
    pub fn forkFromCheckpoint(self: *Tree, checkpoint_id: u32, confirmed: bool) Error!u32 {
        if (!confirmed) return error.ConfirmationRequired;
        const node = try self.get(checkpoint_id);
        if (!node.checkpoint) return error.NotCheckpoint;
        self.head_id = checkpoint_id;
        self.paused = false;
        return checkpoint_id;
    }

    pub fn merge(_: *Tree, _: u32, _: u32) Error!void {
        return error.MergeForbidden;
    }

    fn own(self: *Tree, text: []const u8) Error![]u8 {
        const copy = try self.allocator.dupe(u8, text);
        errdefer self.allocator.free(copy);
        try self.owned_text.append(self.allocator, copy);
        return copy;
    }
};

pub fn authorizeFork(is_group: bool, is_host: bool, confirmed: bool) Error!void {
    if (!confirmed) return error.ConfirmationRequired;
    if (is_group and !is_host) return error.HostRequired;
}

test "nodes store only parent and delta entries" {
    const allocator = std.testing.allocator;
    var tree = Tree.init(allocator);
    defer tree.deinit();

    const root = try tree.append(null, &.{
        .{ .visibility = .public, .text = "lobby open" },
    }, true);
    const child = try tree.append(root, &.{
        .{ .visibility = .player, .player_id = "ada", .text = "search the desk" },
        .{ .visibility = .gm, .text = "hidden ambush" },
    }, false);

    const node = try tree.get(child);
    try std.testing.expectEqual(root, node.parent_id.?);
    try std.testing.expectEqual(@as(usize, 2), node.entries.len);
    try std.testing.expectEqual(Visibility.player, node.entries[0].visibility);
    try std.testing.expectEqual(Visibility.gm, node.entries[1].visibility);

    const path = try tree.viewPath(allocator, child);
    defer allocator.free(path);
    try std.testing.expectEqual(@as(usize, 3), path.len);
    try std.testing.expectEqualStrings("lobby open", path[0].text);
    try std.testing.expectEqualStrings("search the desk", path[1].text);
}

test "fork requires a checkpoint and confirmation" {
    const allocator = std.testing.allocator;
    var tree = Tree.init(allocator);
    defer tree.deinit();

    const root = try tree.append(null, &.{
        .{ .visibility = .public, .text = "start" },
    }, true);
    const later = try tree.append(root, &.{
        .{ .visibility = .public, .text = "later" },
    }, false);

    try std.testing.expectError(error.ConfirmationRequired, tree.forkFromCheckpoint(root, false));
    try std.testing.expectError(error.NotCheckpoint, tree.forkFromCheckpoint(later, true));
    try std.testing.expectEqual(root, try tree.forkFromCheckpoint(root, true));
    try std.testing.expectError(error.MergeForbidden, tree.merge(root, later));
    try authorizeFork(true, true, true);
    try std.testing.expectError(error.HostRequired, authorizeFork(true, false, true));
}

test "player visibility requires a player id" {
    const allocator = std.testing.allocator;
    var tree = Tree.init(allocator);
    defer tree.deinit();
    try std.testing.expectError(error.InvalidVisibility, tree.append(null, &.{
        .{ .visibility = .player, .text = "secret" },
    }, false));
}
