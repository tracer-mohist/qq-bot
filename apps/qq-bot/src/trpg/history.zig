//! Local history-tree adapter for the intended `packages/trpg-core` history API.
//!
//! Nodes are append-only and store `parent_id` plus delta entries. The full
//! message list is never copied per node.

const std = @import("std");
const Allocator = std.mem.Allocator;
const ports = @import("../ports.zig");

pub const Visibility = enum { public, player, gm };
pub const max_children: u8 = 7;
pub const Error = error{TooManyChildren} || Allocator.Error;

pub const Entry = struct {
    visibility: Visibility,
    reader_id: []u8,
    role: ports.ChatTurn.Role,
    text: []u8,
};

pub const Node = struct {
    id: u64,
    parent_id: ?u64,
    checkpoint: bool = false,
    entries: std.ArrayList(Entry) = .empty,
};

pub const Tree = struct {
    allocator: Allocator,
    nodes: std.ArrayList(Node) = .empty,
    leaf_id: ?u64 = null,
    next_id: u64 = 1,

    pub fn init(allocator: Allocator) Tree {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *Tree) void {
        for (self.nodes.items) |*node| freeNode(self.allocator, node);
        self.nodes.deinit(self.allocator);
        self.* = undefined;
    }

    pub fn append(
        self: *Tree,
        visibility: Visibility,
        reader_id: []const u8,
        role: ports.ChatTurn.Role,
        text: []const u8,
        checkpoint: bool,
    ) Error!u64 {
        if (self.leaf_id) |parent| {
            if (self.childCount(parent) >= max_children) return error.TooManyChildren;
        }
        var node = Node{
            .id = self.next_id,
            .parent_id = self.leaf_id,
            .checkpoint = checkpoint,
        };
        errdefer freeNode(self.allocator, &node);
        try node.entries.append(self.allocator, .{
            .visibility = visibility,
            .reader_id = try self.allocator.dupe(u8, reader_id),
            .role = role,
            .text = try self.allocator.dupe(u8, text),
        });
        try self.nodes.append(self.allocator, node);
        self.leaf_id = node.id;
        self.next_id += 1;
        return node.id;
    }

    pub fn markCheckpoint(self: *Tree) void {
        if (self.leaf_id) |leaf| {
            if (self.find(leaf)) |node| node.checkpoint = true;
        }
    }

    pub fn find(self: *Tree, id: u64) ?*Node {
        for (self.nodes.items) |*node| {
            if (node.id == id) return node;
        }
        return null;
    }

    pub fn isCheckpoint(self: *Tree, id: u64) bool {
        const node = self.find(id) orelse return false;
        return node.checkpoint;
    }

    pub fn childCount(self: *const Tree, parent_id: u64) u8 {
        var count: u8 = 0;
        for (self.nodes.items) |node| {
            if (node.parent_id) |parent| {
                if (parent == parent_id) count += 1;
            }
        }
        return count;
    }

    pub fn encode(self: *const Tree, allocator: Allocator, session_key: []const u8) Allocator.Error![]u8 {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(allocator);
        for (self.nodes.items) |node| {
            try out.print(allocator, "N {s} {d} {?d} {d}\n", .{
                session_key,
                node.id,
                node.parent_id,
                @intFromBool(node.checkpoint),
            });
            for (node.entries.items) |entry| {
                try out.print(allocator, "E {s} {s}\n", .{ @tagName(entry.visibility), entry.text });
            }
        }
        return out.toOwnedSlice(allocator);
    }

    /// Active path from root to leaf. Caller frees the returned slice, not the nodes.
    pub fn activePath(self: *const Tree, allocator: Allocator) Allocator.Error![]u64 {
        var ids: std.ArrayList(u64) = .empty;
        errdefer ids.deinit(allocator);
        var current = self.leaf_id;
        while (current) |id| {
            try ids.append(allocator, id);
            current = parentOf(self, id);
        }
        std.mem.reverse(u64, ids.items);
        return ids.toOwnedSlice(allocator);
    }

    pub fn clonePrefix(self: *const Tree, allocator: Allocator, checkpoint_id: u64) Error!Tree {
        var cloned = Tree.init(allocator);
        errdefer cloned.deinit();
        const path = try self.activePathTo(allocator, checkpoint_id);
        defer allocator.free(path);
        for (path) |id| {
            const node = findConst(self, id) orelse continue;
            for (node.entries.items) |entry| {
                _ = try cloned.append(entry.visibility, entry.reader_id, entry.role, entry.text, node.checkpoint);
            }
        }
        return cloned;
    }

    fn activePathTo(self: *const Tree, allocator: Allocator, leaf: u64) Allocator.Error![]u64 {
        var ids: std.ArrayList(u64) = .empty;
        errdefer ids.deinit(allocator);
        var current: ?u64 = leaf;
        while (current) |id| {
            try ids.append(allocator, id);
            current = parentOf(self, id);
        }
        std.mem.reverse(u64, ids.items);
        return ids.toOwnedSlice(allocator);
    }
};

fn parentOf(tree: *const Tree, id: u64) ?u64 {
    const node = findConst(tree, id) orelse return null;
    return node.parent_id;
}

fn findConst(tree: *const Tree, id: u64) ?*const Node {
    for (tree.nodes.items) |*node| {
        if (node.id == id) return node;
    }
    return null;
}

fn freeNode(allocator: Allocator, node: *Node) void {
    for (node.entries.items) |entry| {
        allocator.free(entry.reader_id);
        allocator.free(entry.text);
    }
    node.entries.deinit(allocator);
}

test "nodes store parent deltas only" {
    var tree = Tree.init(std.testing.allocator);
    defer tree.deinit();
    _ = try tree.append(.public, "", .user, "one", false);
    const second = try tree.append(.public, "", .assistant, "two", true);
    try std.testing.expectEqual(@as(?u64, 1), tree.find(second).?.parent_id);
    try std.testing.expect(tree.isCheckpoint(second));
    const path = try tree.activePath(std.testing.allocator);
    defer std.testing.allocator.free(path);
    try std.testing.expectEqual(@as(usize, 2), path.len);
}
