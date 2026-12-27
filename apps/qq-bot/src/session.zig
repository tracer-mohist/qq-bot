//! SessionStore projection over an append-only history tree.
//!
//! Turn code uses `open`, `appendUser`, `appendAssistant`, and `modelMessages`.
//! Chat keys are `(chat_type, openid)` and never Gateway `session_id`.
//! The interaction tree is `packages/trpg-core/history.zig`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const ports = @import("ports.zig");
const trpg_core = @import("trpg_core");
const history = trpg_core.history;

pub const Session = struct {
    key: []u8,
    tree: history.Tree,
    table_id: ?[]u8 = null,
    active_game_id: ?[]u8 = null,

    pub fn deinit(self: *Session, allocator: Allocator) void {
        allocator.free(self.key);
        self.tree.deinit();
        if (self.table_id) |table_id| allocator.free(table_id);
        if (self.active_game_id) |game_id| allocator.free(game_id);
        self.* = undefined;
    }
};

pub const Defaults = struct {
    compress_context_turns: u32 = 12,
    evict_paused_games: bool = false,
    delete_persisted: bool = false,
};

pub const SessionStore = struct {
    allocator: Allocator,
    defaults: Defaults,
    sessions: std.StringHashMap(*Session),

    pub fn init(allocator: Allocator, compress_context_turns: u32) SessionStore {
        return .{
            .allocator = allocator,
            .defaults = .{ .compress_context_turns = compress_context_turns },
            .sessions = std.StringHashMap(*Session).init(allocator),
        };
    }

    pub fn deinit(self: *SessionStore) void {
        var it = self.sessions.iterator();
        while (it.next()) |entry| {
            entry.value_ptr.*.deinit(self.allocator);
            self.allocator.destroy(entry.value_ptr.*);
        }
        self.sessions.deinit();
        self.* = undefined;
    }

    pub fn conversationKey(allocator: Allocator, message: ports.InboundMessage) Allocator.Error![]u8 {
        return switch (message.kind) {
            .c2c => std.fmt.allocPrint(allocator, "c2c:{s}", .{message.user_openid}),
            .group => std.fmt.allocPrint(allocator, "group:{s}", .{message.group_openid}),
        };
    }

    pub fn actorId(message: ports.InboundMessage) []const u8 {
        return switch (message.kind) {
            .c2c => message.user_openid,
            .group => message.member_openid,
        };
    }

    pub fn open(self: *SessionStore, key: []const u8) Allocator.Error!*Session {
        if (self.sessions.get(key)) |session| return session;
        const session = try self.allocator.create(Session);
        errdefer self.allocator.destroy(session);
        session.* = .{
            .key = try self.allocator.dupe(u8, key),
            .tree = history.Tree.init(self.allocator),
        };
        try self.sessions.put(session.key, session);
        return session;
    }

    pub fn appendUser(self: *SessionStore, session: *Session, text: []const u8) history.Error!void {
        try self.appendUserMsg(session, text, null);
    }

    pub fn appendUserMsg(self: *SessionStore, session: *Session, text: []const u8, qq_msg_id: ?[]const u8) history.Error!void {
        _ = self;
        _ = qq_msg_id;
        _ = try session.tree.append(session.tree.head_id, &.{
            .{ .visibility = .public, .role = .user, .text = text },
        }, false);
    }

    pub fn appendAssistant(self: *SessionStore, session: *Session, text: []const u8) history.Error!void {
        _ = self;
        _ = try session.tree.append(session.tree.head_id, &.{
            .{ .visibility = .public, .role = .assistant, .text = text },
        }, false);
    }

    pub fn appendPlayer(self: *SessionStore, session: *Session, reader_id: []const u8, text: []const u8) history.Error!void {
        _ = self;
        _ = try session.tree.append(session.tree.head_id, &.{
            .{ .visibility = .player, .player_id = reader_id, .role = .user, .text = text },
        }, false);
    }

    pub fn checkpoint(self: *SessionStore, session: *Session) void {
        _ = self;
        const head = session.tree.head_id orelse return;
        _ = session.tree.append(head, &.{}, true) catch {};
    }

    pub fn recordActiveGame(self: *SessionStore, session: *Session, game_id: []const u8) Allocator.Error!void {
        if (session.active_game_id) |existing| self.allocator.free(existing);
        session.active_game_id = try self.allocator.dupe(u8, game_id);
        if (session.table_id) |existing| self.allocator.free(existing);
        session.table_id = try self.allocator.dupe(u8, game_id);
    }

    /// Per-reader model context from the active path. Compression windows the
    /// newest turns and does not delete history nodes.
    pub fn modelMessages(self: *SessionStore, session: *const Session, allocator: Allocator) Allocator.Error![]ports.ChatTurn {
        return self.modelMessagesFor(session, "", allocator);
    }

    pub fn modelMessagesFor(
        self: *SessionStore,
        session: *const Session,
        reader_id: []const u8,
        allocator: Allocator,
    ) Allocator.Error![]ports.ChatTurn {
        const path = session.tree.viewHead(allocator) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return allocator.alloc(ports.ChatTurn, 0),
        };
        defer allocator.free(path);
        var collected: std.ArrayList(ports.ChatTurn) = .empty;
        errdefer collected.deinit(allocator);
        for (path) |entry| {
            if (!visibleTo(entry, reader_id)) continue;
            try collected.append(allocator, .{
                .role = switch (entry.role) {
                    .user => .user,
                    .assistant => .assistant,
                },
                .content = entry.text,
            });
        }
        const window: usize = self.defaults.compress_context_turns;
        if (collected.items.len > window) {
            const start = collected.items.len - window;
            const sliced = try allocator.dupe(ports.ChatTurn, collected.items[start..]);
            collected.deinit(allocator);
            return sliced;
        }
        return collected.toOwnedSlice(allocator);
    }

    pub fn appendDeliberation(self: *SessionStore, session: *Session, text: []const u8) history.Error!void {
        _ = self;
        if (text.len == 0) return;
        _ = try session.tree.append(session.tree.head_id, &.{
            .{ .visibility = .gm, .role = .assistant, .text = text },
        }, false);
    }

    pub fn encodeChannels(self: *SessionStore, allocator: Allocator) Allocator.Error![]u8 {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(allocator);
        var it = self.sessions.iterator();
        while (it.next()) |entry| {
            const session = entry.value_ptr.*;
            const game_id = session.active_game_id orelse continue;
            try appendEscaped(allocator, &out, session.key);
            try out.append(allocator, '\t');
            try appendEscaped(allocator, &out, game_id);
            try out.append(allocator, '\n');
        }
        return out.toOwnedSlice(allocator);
    }

    pub fn loadChannels(self: *SessionStore, bytes: []const u8) Allocator.Error!void {
        var lines = std.mem.splitScalar(u8, bytes, '\n');
        while (lines.next()) |line| {
            if (line.len == 0) continue;
            const tab = std.mem.indexOfScalar(u8, line, '\t') orelse continue;
            const key = try unescape(self.allocator, line[0..tab]);
            defer self.allocator.free(key);
            const game_id = try unescape(self.allocator, line[tab + 1 ..]);
            defer self.allocator.free(game_id);
            const session = try self.open(key);
            try self.recordActiveGame(session, game_id);
        }
    }

    pub fn exportBiography(self: *SessionStore, session: *const Session, allocator: Allocator) Allocator.Error![]u8 {
        _ = self;
        const path = session.tree.viewHead(allocator) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return allocator.dupe(u8, ""),
        };
        defer allocator.free(path);
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(allocator);
        for (path) |entry| {
            if (entry.visibility == .gm) continue;
            try out.appendSlice(allocator, entry.text);
            try out.append(allocator, '\n');
        }
        return out.toOwnedSlice(allocator);
    }

    pub fn viewHistory(self: *SessionStore, session: *const Session, allocator: Allocator) Allocator.Error![]u8 {
        _ = self;
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(allocator);
        var current = session.tree.head_id;
        var ids: std.ArrayList(u32) = .empty;
        defer ids.deinit(allocator);
        while (current) |id| {
            try ids.append(allocator, id);
            const node = session.tree.get(id) catch break;
            current = node.parent_id;
        }
        var i = ids.items.len;
        while (i > 0) {
            i -= 1;
            const node = session.tree.get(ids.items[i]) catch continue;
            if (!node.checkpoint) continue;
            try out.print(allocator, "{d} ", .{node.id});
        }
        if (out.items.len == 0) try out.appendSlice(allocator, "none");
        return out.toOwnedSlice(allocator);
    }

    /// One persisted history representation: session keys, parent links,
    /// visibility, roles, and checkpoints.
    pub fn encode(self: *SessionStore, allocator: Allocator) Allocator.Error![]u8 {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(allocator);
        var it = self.sessions.iterator();
        while (it.next()) |entry| {
            const session = entry.value_ptr.*;
            try out.appendSlice(allocator, "S ");
            try appendEscaped(allocator, &out, session.key);
            try out.append(allocator, '\n');
            if (session.active_game_id) |game_id| {
                try out.appendSlice(allocator, "G ");
                try appendEscaped(allocator, &out, game_id);
                try out.append(allocator, '\n');
            }
            if (session.tree.head_id) |head| {
                try out.print(allocator, "H {d} {d}\n", .{ head, @intFromBool(session.tree.paused) });
            } else {
                try out.print(allocator, "H - {d}\n", .{@intFromBool(session.tree.paused)});
            }
            for (session.tree.nodes.items) |node| {
                try out.print(allocator, "N {d} ", .{node.id});
                if (node.parent_id) |parent| {
                    try out.print(allocator, "{d}", .{parent});
                } else {
                    try out.append(allocator, '-');
                }
                try out.print(allocator, " {d}\n", .{@intFromBool(node.checkpoint)});
                for (node.entries) |item| {
                    try out.appendSlice(allocator, "E ");
                    try out.appendSlice(allocator, @tagName(item.visibility));
                    try out.append(allocator, ' ');
                    try out.appendSlice(allocator, @tagName(item.role));
                    try out.append(allocator, ' ');
                    try appendEscaped(allocator, &out, item.player_id);
                    try out.append(allocator, ' ');
                    try appendEscaped(allocator, &out, item.text);
                    try out.append(allocator, '\n');
                }
            }
        }
        return out.toOwnedSlice(allocator);
    }

    pub fn load(self: *SessionStore, bytes: []const u8) history.Error!void {
        var current: ?*Session = null;
        var pending_parent: ?u32 = null;
        var pending_checkpoint = false;
        var pending_open = false;
        var pending_head: ?[]const u8 = null;
        var pending: std.ArrayList(history.Entry) = .empty;
        defer pending.deinit(self.allocator);
        var owned: std.ArrayList([]u8) = .empty;
        defer {
            for (owned.items) |text| self.allocator.free(text);
            owned.deinit(self.allocator);
        }

        var lines = std.mem.splitScalar(u8, bytes, '\n');
        while (lines.next()) |line| {
            if (line.len < 2) continue;
            switch (line[0]) {
                'S' => {
                    try flushNode(current, &pending_open, pending_parent, pending_checkpoint, &pending);
                    if (current) |session| {
                        if (pending_head) |head| try parseHead(session, head);
                    }
                    pending_head = null;
                    const payload = try unescape(self.allocator, line[2..]);
                    defer self.allocator.free(payload);
                    current = try self.open(payload);
                },
                'G' => if (current) |session| {
                    const payload = try unescape(self.allocator, line[2..]);
                    defer self.allocator.free(payload);
                    try self.recordActiveGame(session, payload);
                },
                'H' => pending_head = line[2..],
                'N' => {
                    try flushNode(current, &pending_open, pending_parent, pending_checkpoint, &pending);
                    const parsed = parseNode(line[2..]) orelse continue;
                    pending_parent = parsed.parent_id;
                    pending_checkpoint = parsed.checkpoint;
                    pending_open = true;
                },
                'E' => if (pending_open) {
                    const entry = try parseEntry(self.allocator, line[2..], &owned);
                    try pending.append(self.allocator, entry);
                },
                else => {},
            }
        }
        try flushNode(current, &pending_open, pending_parent, pending_checkpoint, &pending);
        if (current) |session| {
            if (pending_head) |head| try parseHead(session, head);
        }
    }
};

fn flushNode(
    current: ?*Session,
    pending_open: *bool,
    parent_id: ?u32,
    checkpoint: bool,
    pending: *std.ArrayList(history.Entry),
) history.Error!void {
    if (!pending_open.*) return;
    pending_open.* = false;
    const session = current orelse {
        pending.clearRetainingCapacity();
        return;
    };
    _ = try session.tree.append(parent_id, pending.items, checkpoint);
    pending.clearRetainingCapacity();
}

fn parseHead(session: *Session, payload: []const u8) history.Error!void {
    var parts = std.mem.tokenizeScalar(u8, payload, ' ');
    const head_text = parts.next() orelse return;
    const paused_text = parts.next() orelse "0";
    session.tree.paused = std.mem.eql(u8, paused_text, "1");
    if (std.mem.eql(u8, head_text, "-")) {
        session.tree.head_id = null;
        return;
    }
    session.tree.head_id = std.fmt.parseInt(u32, head_text, 10) catch return error.UnknownNode;
}

fn parseNode(payload: []const u8) ?struct { parent_id: ?u32, checkpoint: bool } {
    var parts = std.mem.tokenizeScalar(u8, payload, ' ');
    _ = parts.next() orelse return null;
    const parent_text = parts.next() orelse return null;
    const checkpoint_text = parts.next() orelse return null;
    const parent_id: ?u32 = if (std.mem.eql(u8, parent_text, "-"))
        null
    else
        std.fmt.parseInt(u32, parent_text, 10) catch return null;
    return .{
        .parent_id = parent_id,
        .checkpoint = std.mem.eql(u8, checkpoint_text, "1"),
    };
}

fn parseEntry(allocator: Allocator, payload: []const u8, owned: *std.ArrayList([]u8)) history.Error!history.Entry {
    const vis_end = std.mem.indexOfScalar(u8, payload, ' ') orelse return error.InvalidVisibility;
    const visibility = std.meta.stringToEnum(history.Visibility, payload[0..vis_end]) orelse return error.InvalidVisibility;
    const rest = payload[vis_end + 1 ..];
    const role_end = std.mem.indexOfScalar(u8, rest, ' ') orelse return error.InvalidVisibility;
    const role = std.meta.stringToEnum(history.Entry.Role, rest[0..role_end]) orelse return error.InvalidVisibility;
    const after_role = rest[role_end + 1 ..];
    const player_end = std.mem.indexOfScalar(u8, after_role, ' ') orelse after_role.len;
    const player_id = try unescape(allocator, after_role[0..player_end]);
    try owned.append(allocator, player_id);
    const text = if (player_end < after_role.len)
        try unescape(allocator, after_role[player_end + 1 ..])
    else
        try allocator.dupe(u8, "");
    try owned.append(allocator, text);
    return .{
        .visibility = visibility,
        .player_id = player_id,
        .role = role,
        .text = text,
    };
}

fn visibleTo(entry: history.Entry, reader_id: []const u8) bool {
    return switch (entry.visibility) {
        .public => true,
        .gm => false,
        .player => reader_id.len == 0 or std.mem.eql(u8, entry.player_id, reader_id),
    };
}

fn appendEscaped(allocator: Allocator, out: *std.ArrayList(u8), text: []const u8) Allocator.Error!void {
    for (text) |c| {
        switch (c) {
            '\\' => try out.appendSlice(allocator, "\\\\"),
            '\n' => try out.appendSlice(allocator, "\\n"),
            else => try out.append(allocator, c),
        }
    }
}

fn unescape(allocator: Allocator, text: []const u8) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var i: usize = 0;
    while (i < text.len) : (i += 1) {
        if (text[i] == '\\' and i + 1 < text.len) {
            i += 1;
            try out.append(allocator, if (text[i] == 'n') '\n' else text[i]);
        } else {
            try out.append(allocator, text[i]);
        }
    }
    return out.toOwnedSlice(allocator);
}

fn expectTurnsEqual(expected: []const ports.ChatTurn, actual: []const ports.ChatTurn) !void {
    try std.testing.expectEqual(expected.len, actual.len);
    for (expected, actual) |left, right| {
        try std.testing.expectEqual(left.role, right.role);
        try std.testing.expectEqualStrings(left.content, right.content);
    }
}

test "C2C and group sessions use distinct keys" {
    const allocator = std.testing.allocator;
    const c2c = try SessionStore.conversationKey(allocator, .{
        .kind = .c2c,
        .message_id = "m1",
        .content = "hi",
        .user_openid = "user-a",
    });
    defer allocator.free(c2c);
    const group = try SessionStore.conversationKey(allocator, .{
        .kind = .group,
        .message_id = "m2",
        .content = "hi",
        .group_openid = "group-a",
        .member_openid = "member-a",
    });
    defer allocator.free(group);
    try std.testing.expectEqualStrings("c2c:user-a", c2c);
    try std.testing.expectEqualStrings("group:group-a", group);
}

test "modelMessages windows compressed active path" {
    var store = SessionStore.init(std.testing.allocator, 2);
    defer store.deinit();
    const session = try store.open("c2c:user-a");
    try store.appendUser(session, "one");
    try store.appendAssistant(session, "two");
    try store.appendUser(session, "three");
    const turns = try store.modelMessages(session, std.testing.allocator);
    defer std.testing.allocator.free(turns);
    try std.testing.expectEqual(@as(usize, 2), turns.len);
    try std.testing.expectEqualStrings("two", turns[0].content);
    try std.testing.expectEqualStrings("three", turns[1].content);
}

test "channel record stores the active game id" {
    var store = SessionStore.init(std.testing.allocator, 8);
    defer store.deinit();
    const session = try store.open("group:g1");
    try store.recordActiveGame(session, "game-2");
    try std.testing.expectEqualStrings("game-2", session.active_game_id.?);
}

test "persist and reload restore parent_id and modelMessages" {
    var store = SessionStore.init(std.testing.allocator, 12);
    defer store.deinit();
    const session = try store.open("c2c:user-a");
    try store.appendUser(session, "hello");
    try store.appendDeliberation(session, "secret plan");
    try store.appendAssistant(session, "hi");
    store.checkpoint(session);
    try store.appendPlayer(session, "ada", "look around");

    const before = try store.modelMessages(session, std.testing.allocator);
    defer std.testing.allocator.free(before);
    const encoded = try store.encode(std.testing.allocator);
    defer std.testing.allocator.free(encoded);
    try std.testing.expect(std.mem.indexOf(u8, encoded, "N ") != null);
    try std.testing.expect(std.mem.indexOf(u8, encoded, "U ") == null);

    var parent_ids: [8]?u32 = undefined;
    const node_count = session.tree.nodeCount();
    try std.testing.expect(node_count <= parent_ids.len);
    for (0..node_count) |index| {
        parent_ids[index] = (try session.tree.get(@intCast(index))).parent_id;
    }
    const head_before = session.tree.head_id;

    var restored = SessionStore.init(std.testing.allocator, 12);
    defer restored.deinit();
    try restored.load(encoded);
    const loaded = restored.sessions.get("c2c:user-a").?;
    try std.testing.expectEqual(node_count, loaded.tree.nodeCount());
    try std.testing.expectEqual(head_before, loaded.tree.head_id);
    for (0..node_count) |index| {
        const node = try loaded.tree.get(@intCast(index));
        try std.testing.expectEqual(parent_ids[index], node.parent_id);
    }
    const after = try restored.modelMessages(loaded, std.testing.allocator);
    defer std.testing.allocator.free(after);
    try expectTurnsEqual(before, after);
}

test "GM entries stay out of player modelMessages and biography" {
    var store = SessionStore.init(std.testing.allocator, 8);
    defer store.deinit();
    const session = try store.open("group:g1");
    try store.appendUser(session, "hello");
    try store.appendDeliberation(session, "secret plan");
    try store.appendAssistant(session, "hi");
    const turns = try store.modelMessages(session, std.testing.allocator);
    defer std.testing.allocator.free(turns);
    for (turns) |turn| try std.testing.expect(std.mem.indexOf(u8, turn.content, "secret plan") == null);
    const bio = try store.exportBiography(session, std.testing.allocator);
    defer std.testing.allocator.free(bio);
    try std.testing.expect(std.mem.indexOf(u8, bio, "secret plan") == null);
    try std.testing.expect(std.mem.indexOf(u8, bio, "hello") != null);
}

test "an eighth child at one tree level is rejected" {
    var store = SessionStore.init(std.testing.allocator, 8);
    defer store.deinit();
    const session = try store.open("c2c:user-a");
    const root = try session.tree.append(null, &.{
        .{ .visibility = .public, .text = "root" },
    }, true);
    var i: u8 = 0;
    while (i < history.max_children) : (i += 1) {
        _ = try session.tree.append(root, &.{
            .{ .visibility = .public, .text = "child" },
        }, false);
    }
    try std.testing.expectError(error.TooManyChildren, session.tree.append(root, &.{
        .{ .visibility = .public, .text = "overflow" },
    }, false));
}
