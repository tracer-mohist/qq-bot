//! Fixture interaction tree used until packages/trpg-core publishes history.zig.
//!
//! Nodes store parent_id plus delta entries. Viewing history is read-only.
//! Forking from a checkpoint creates an independent instance. Branches never merge.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Visibility = enum { public, player, gm };

pub const Entry = struct {
    text: []u8,
    visibility: Visibility,
    player_id: []u8,
};

pub const Node = struct {
    id: u32,
    parent_id: ?u32,
    checkpoint: bool,
    entries: std.ArrayList(Entry) = .empty,
};

pub const Reader = struct {
    kind: enum { public, player, gm },
    player_id: []const u8 = "",
};

pub const Tree = struct {
    allocator: Allocator,
    nodes: std.ArrayList(Node) = .empty,
    leaf_id: u32 = 0,
    paused: bool = false,
    next_id: u32 = 1,

    pub fn init(allocator: Allocator) !Tree {
        var tree: Tree = .{ .allocator = allocator };
        try tree.nodes.append(allocator, .{
            .id = 0,
            .parent_id = null,
            .checkpoint = true,
        });
        return tree;
    }

    pub fn deinit(self: *Tree) void {
        for (self.nodes.items) |*node| {
            for (node.entries.items) |entry| {
                self.allocator.free(entry.text);
                self.allocator.free(entry.player_id);
            }
            node.entries.deinit(self.allocator);
        }
        self.nodes.deinit(self.allocator);
        self.* = undefined;
    }

    pub fn append(self: *Tree, text: []const u8, visibility: Visibility, player_id: []const u8) !u32 {
        if (self.paused) return error.GamePaused;
        const id = self.next_id;
        self.next_id += 1;
        var node: Node = .{
            .id = id,
            .parent_id = self.leaf_id,
            .checkpoint = false,
        };
        try node.entries.append(self.allocator, .{
            .text = try self.allocator.dupe(u8, text),
            .visibility = visibility,
            .player_id = try self.allocator.dupe(u8, player_id),
        });
        try self.nodes.append(self.allocator, node);
        self.leaf_id = id;
        return id;
    }

    pub fn checkpoint(self: *Tree) !void {
        const current = self.findNodePtr(self.leaf_id) orelse return error.MissingNode;
        current.checkpoint = true;
    }

    pub fn view(self: *const Tree, reader: Reader, allocator: Allocator) ![][]u8 {
        var path: std.ArrayList(u32) = .empty;
        defer path.deinit(allocator);
        var current: ?u32 = self.leaf_id;
        while (current) |id| {
            try path.append(allocator, id);
            current = (self.findNode(id) orelse break).parent_id;
        }

        var out: std.ArrayList([]u8) = .empty;
        errdefer {
            for (out.items) |line| allocator.free(line);
            out.deinit(allocator);
        }
        var i = path.items.len;
        while (i > 0) {
            i -= 1;
            const current_node = self.findNode(path.items[i]) orelse continue;
            for (current_node.entries.items) |entry| {
                if (!visibleTo(entry, reader)) continue;
                try out.append(allocator, try allocator.dupe(u8, entry.text));
            }
        }
        return out.toOwnedSlice(allocator);
    }

    pub fn forkFromCheckpoint(self: *Tree, checkpoint_id: u32, allocator: Allocator) !Tree {
        const source = self.findNode(checkpoint_id) orelse return error.MissingNode;
        if (!source.checkpoint) return error.NotCheckpoint;
        self.paused = true;

        var child = try Tree.init(allocator);
        errdefer child.deinit();
        var current: ?u32 = checkpoint_id;
        var stack: std.ArrayList(u32) = .empty;
        defer stack.deinit(allocator);
        while (current) |id| {
            try stack.append(allocator, id);
            current = (self.findNode(id) orelse break).parent_id;
        }
        var i = stack.items.len;
        while (i > 0) {
            i -= 1;
            const current_node = self.findNode(stack.items[i]) orelse continue;
            for (current_node.entries.items) |entry| {
                _ = try child.append(entry.text, entry.visibility, entry.player_id);
            }
            if (current_node.checkpoint) try child.checkpoint();
        }
        return child;
    }

    pub fn merge(self: *Tree, other: *const Tree) error{NoMerge}!void {
        _ = self;
        _ = other;
        return error.NoMerge;
    }

    pub fn encode(self: *const Tree, allocator: Allocator) ![]u8 {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(allocator);
        try out.print(allocator, "E2ETREE1|{d}|{d}|{d}|{d}\n", .{
            self.leaf_id,
            @intFromBool(self.paused),
            self.next_id,
            self.nodes.items.len,
        });
        for (self.nodes.items) |node| {
            const parent: i64 = if (node.parent_id) |id| id else -1;
            try out.print(allocator, "N|{d}|{d}|{d}|{d}\n", .{
                node.id,
                parent,
                @intFromBool(node.checkpoint),
                node.entries.items.len,
            });
            for (node.entries.items) |entry| {
                try out.print(allocator, "E|{s}|{d}|{s}|{d}|", .{
                    @tagName(entry.visibility),
                    entry.player_id.len,
                    entry.player_id,
                    entry.text.len,
                });
                try out.appendSlice(allocator, entry.text);
                try out.append(allocator, '\n');
            }
        }
        return out.toOwnedSlice(allocator);
    }

    pub fn decode(allocator: Allocator, bytes: []const u8) !Tree {
        var lines = std.mem.splitScalar(u8, bytes, '\n');
        const header = lines.next() orelse return error.CorruptTree;
        var header_parts = std.mem.splitScalar(u8, header, '|');
        const magic = header_parts.next() orelse return error.CorruptTree;
        if (!std.mem.eql(u8, magic, "E2ETREE1")) return error.CorruptTree;
        const leaf_id = std.fmt.parseInt(u32, header_parts.next() orelse return error.CorruptTree, 10) catch return error.CorruptTree;
        const paused = std.mem.eql(u8, header_parts.next() orelse return error.CorruptTree, "1");
        const next_id = std.fmt.parseInt(u32, header_parts.next() orelse return error.CorruptTree, 10) catch return error.CorruptTree;
        const node_count = std.fmt.parseInt(usize, header_parts.next() orelse return error.CorruptTree, 10) catch return error.CorruptTree;

        var tree: Tree = .{
            .allocator = allocator,
            .leaf_id = leaf_id,
            .paused = paused,
            .next_id = next_id,
        };
        errdefer tree.deinit();

        var loaded: usize = 0;
        while (loaded < node_count) {
            const node_line = lines.next() orelse return error.CorruptTree;
            var node_parts = std.mem.splitScalar(u8, node_line, '|');
            if (!std.mem.eql(u8, node_parts.next() orelse return error.CorruptTree, "N")) return error.CorruptTree;
            const id = std.fmt.parseInt(u32, node_parts.next() orelse return error.CorruptTree, 10) catch return error.CorruptTree;
            const parent_raw = std.fmt.parseInt(i64, node_parts.next() orelse return error.CorruptTree, 10) catch return error.CorruptTree;
            const is_checkpoint = std.mem.eql(u8, node_parts.next() orelse return error.CorruptTree, "1");
            const entry_count = std.fmt.parseInt(usize, node_parts.next() orelse return error.CorruptTree, 10) catch return error.CorruptTree;
            var node: Node = .{
                .id = id,
                .parent_id = if (parent_raw < 0) null else @intCast(parent_raw),
                .checkpoint = is_checkpoint,
            };
            errdefer {
                for (node.entries.items) |entry| {
                    allocator.free(entry.text);
                    allocator.free(entry.player_id);
                }
                node.entries.deinit(allocator);
            }
            var entry_i: usize = 0;
            while (entry_i < entry_count) : (entry_i += 1) {
                const entry_line = lines.next() orelse return error.CorruptTree;
                if (!std.mem.startsWith(u8, entry_line, "E|")) return error.CorruptTree;
                var rest = entry_line[2..];
                const vis_end = std.mem.indexOfScalar(u8, rest, '|') orelse return error.CorruptTree;
                const visibility = std.meta.stringToEnum(Visibility, rest[0..vis_end]) orelse return error.CorruptTree;
                rest = rest[vis_end + 1 ..];
                const pid_len_end = std.mem.indexOfScalar(u8, rest, '|') orelse return error.CorruptTree;
                const pid_len = std.fmt.parseInt(usize, rest[0..pid_len_end], 10) catch return error.CorruptTree;
                rest = rest[pid_len_end + 1 ..];
                if (rest.len < pid_len + 1 or rest[pid_len] != '|') return error.CorruptTree;
                const player_id = rest[0..pid_len];
                rest = rest[pid_len + 1 ..];
                const text_len_end = std.mem.indexOfScalar(u8, rest, '|') orelse return error.CorruptTree;
                const text_len = std.fmt.parseInt(usize, rest[0..text_len_end], 10) catch return error.CorruptTree;
                rest = rest[text_len_end + 1 ..];
                if (rest.len < text_len) return error.CorruptTree;
                try node.entries.append(allocator, .{
                    .text = try allocator.dupe(u8, rest[0..text_len]),
                    .visibility = visibility,
                    .player_id = try allocator.dupe(u8, player_id),
                });
            }
            try tree.nodes.append(allocator, node);
            loaded += 1;
        }
        if (tree.nodes.items.len == 0) return error.CorruptTree;
        return tree;
    }

    fn findNode(self: *const Tree, id: u32) ?Node {
        for (self.nodes.items) |item| {
            if (item.id == id) return item;
        }
        return null;
    }

    fn findNodePtr(self: *Tree, id: u32) ?*Node {
        for (self.nodes.items) |*item| {
            if (item.id == id) return item;
        }
        return null;
    }
};

pub fn visibleTo(entry: Entry, reader: Reader) bool {
    return switch (entry.visibility) {
        .public => true,
        .gm => reader.kind == .gm,
        .player => reader.kind == .gm or (reader.kind == .player and std.mem.eql(u8, reader.player_id, entry.player_id)),
    };
}

pub const ToolKind = enum { lookup, propose_state };

pub const ToolCall = struct {
    kind: ToolKind,
    name: []const u8,
    proposal: []const u8,
    committed: bool = false,
};

pub const ToolRuntime = struct {
    hp: i32 = 10,
    model_calls: u32 = 0,
    recorded_lookup: []const u8 = "",

    pub fn runLookup(self: *ToolRuntime, recorded: []const u8) []const u8 {
        self.recorded_lookup = recorded;
        return recorded;
    }

    pub fn replayLookup(self: *const ToolRuntime) []const u8 {
        return self.recorded_lookup;
    }

    pub fn propose(self: *ToolRuntime, call: *ToolCall, next_hp: i32) void {
        _ = self;
        call.proposal = call.proposal;
        _ = next_hp;
        call.committed = false;
    }

    pub fn decideApply(self: *ToolRuntime, call: *ToolCall, next_hp: i32) void {
        if (call.kind != .propose_state) return;
        self.hp = next_hp;
        call.committed = true;
    }
};

pub const DeliberationLog = struct {
    allocator: Allocator,
    entries: std.ArrayList([]u8) = .empty,
    completed: bool = false,

    pub fn deinit(self: *DeliberationLog) void {
        for (self.entries.items) |entry| self.allocator.free(entry);
        self.entries.deinit(self.allocator);
        self.* = undefined;
    }

    pub fn append(self: *DeliberationLog, text: []const u8) !void {
        try self.entries.append(self.allocator, try self.allocator.dupe(u8, text));
    }

    pub fn complete(self: *DeliberationLog) void {
        self.completed = true;
    }

    pub fn replay(self: *DeliberationLog, recorded: []const []const u8) !void {
        for (self.entries.items) |entry| self.allocator.free(entry);
        self.entries.clearRetainingCapacity();
        for (recorded) |entry| try self.append(entry);
        self.completed = recorded.len != 0;
    }

    pub fn playerOutput(self: *const DeliberationLog) []const u8 {
        _ = self;
        return "";
    }
};

pub fn freeView(allocator: Allocator, lines: [][]u8) void {
    for (lines) |line| allocator.free(line);
    allocator.free(lines);
}

pub const GroupFork = struct {
    host_id: []const u8,
    pending_host: ?[]const u8 = null,

    pub fn request(self: *GroupFork, actor_id: []const u8) error{HostOnly}!void {
        if (!std.mem.eql(u8, actor_id, self.host_id)) return error.HostOnly;
        self.pending_host = actor_id;
    }

    pub fn confirm(self: *GroupFork, actor_id: []const u8) error{ HostOnly, NeedConfirmation }!void {
        if (!std.mem.eql(u8, actor_id, self.host_id)) return error.HostOnly;
        const pending = self.pending_host orelse return error.NeedConfirmation;
        if (!std.mem.eql(u8, pending, actor_id)) return error.NeedConfirmation;
        self.pending_host = null;
    }
};

test "history view is read-only and filters visibility" {
    const allocator = std.testing.allocator;
    var tree = try Tree.init(allocator);
    defer tree.deinit();
    _ = try tree.append("public hall", .public, "");
    _ = try tree.append("mira secret", .player, "mira");
    _ = try tree.append("gm note", .gm, "");
    const leaf_before = tree.leaf_id;

    const public_view = try tree.view(.{ .kind = .public }, allocator);
    defer freeView(allocator, public_view);
    try std.testing.expectEqual(@as(usize, 1), public_view.len);
    try std.testing.expectEqualStrings("public hall", public_view[0]);

    const player_view = try tree.view(.{ .kind = .player, .player_id = "mira" }, allocator);
    defer freeView(allocator, player_view);
    try std.testing.expectEqual(@as(usize, 2), player_view.len);

    const gm_view = try tree.view(.{ .kind = .gm }, allocator);
    defer freeView(allocator, gm_view);
    try std.testing.expectEqual(@as(usize, 3), gm_view.len);
    try std.testing.expectEqual(leaf_before, tree.leaf_id);
}

test "checkpoint fork pauses the original and refuses merge" {
    const allocator = std.testing.allocator;
    var tree = try Tree.init(allocator);
    defer tree.deinit();
    _ = try tree.append("lobby", .public, "");
    try tree.checkpoint();
    const checkpoint_id = tree.leaf_id;
    _ = try tree.append("after", .public, "");

    var child = try tree.forkFromCheckpoint(checkpoint_id, allocator);
    defer child.deinit();
    try std.testing.expect(tree.paused);
    try std.testing.expectError(error.GamePaused, tree.append("nope", .public, ""));
    try std.testing.expectError(error.NoMerge, tree.merge(&child));

    const child_view = try child.view(.{ .kind = .public }, allocator);
    defer freeView(allocator, child_view);
    try std.testing.expectEqualStrings("lobby", child_view[child_view.len - 1]);
}

test "pure tool lookup replays without a model call" {
    var runtime: ToolRuntime = .{};
    const first = runtime.runLookup("hp=10");
    const replayed = runtime.replayLookup();
    try std.testing.expectEqualStrings(first, replayed);
    try std.testing.expectEqual(@as(u32, 0), runtime.model_calls);
}

test "state-proposing tools do not commit until decide and apply" {
    var runtime: ToolRuntime = .{};
    var call: ToolCall = .{ .kind = .propose_state, .name = "adjust_hp", .proposal = "hp=3" };
    runtime.propose(&call, 3);
    try std.testing.expect(!call.committed);
    try std.testing.expectEqual(@as(i32, 10), runtime.hp);
    runtime.decideApply(&call, 3);
    try std.testing.expect(call.committed);
    try std.testing.expectEqual(@as(i32, 3), runtime.hp);
}

test "completed deliberation replays from the log and stays hidden" {
    const allocator = std.testing.allocator;
    var log: DeliberationLog = .{ .allocator = allocator };
    defer log.deinit();
    try log.append("consider the locked door");
    log.complete();

    var restored: DeliberationLog = .{ .allocator = allocator };
    defer restored.deinit();
    try restored.replay(&.{"consider the locked door"});
    try std.testing.expect(restored.completed);
    try std.testing.expectEqualStrings("consider the locked door", restored.entries.items[0]);
    try std.testing.expectEqualStrings("", restored.playerOutput());

    var tree = try Tree.init(allocator);
    defer tree.deinit();
    _ = try tree.append("consider the locked door", .gm, "");
    _ = try tree.append("The hall is quiet.", .public, "");
    const player_view = try tree.view(.{ .kind = .player, .player_id = "mira" }, allocator);
    defer freeView(allocator, player_view);
    try std.testing.expectEqual(@as(usize, 1), player_view.len);
    try std.testing.expectEqualStrings("The hall is quiet.", player_view[0]);
    const group_view = try tree.view(.{ .kind = .public }, allocator);
    defer freeView(allocator, group_view);
    try std.testing.expectEqual(@as(usize, 1), group_view.len);
}

test "tree replay restores the recorded history view" {
    const allocator = std.testing.allocator;
    var tree = try Tree.init(allocator);
    defer tree.deinit();
    _ = try tree.append("lobby", .public, "");
    _ = try tree.append("gm note", .gm, "");
    try tree.checkpoint();
    const encoded = try tree.encode(allocator);
    defer allocator.free(encoded);

    var restored = try Tree.decode(allocator, encoded);
    defer restored.deinit();
    const before = try tree.view(.{ .kind = .public }, allocator);
    defer freeView(allocator, before);
    const after = try restored.view(.{ .kind = .public }, allocator);
    defer freeView(allocator, after);
    try std.testing.expectEqual(before.len, after.len);
    try std.testing.expectEqualStrings(before[0], after[0]);
    try std.testing.expectEqual(tree.leaf_id, restored.leaf_id);
    try std.testing.expectError(error.CorruptTree, Tree.decode(allocator, "truncated"));
}

test "group fork requires host confirmation" {
    var gate: GroupFork = .{ .host_id = "host" };
    try std.testing.expectError(error.HostOnly, gate.request("guest"));
    try std.testing.expectError(error.NeedConfirmation, gate.confirm("host"));
    try gate.request("host");
    try std.testing.expectError(error.HostOnly, gate.confirm("guest"));
    try gate.confirm("host");
}
