//! SessionStore projection over an append-only history tree.
//!
//! Turn code uses `open`, `appendUser`, `appendAssistant`, and `modelMessages`.
//! Chat keys are `(chat_type, openid)` and never Gateway `session_id`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const ports = @import("ports.zig");
const history = @import("trpg/history.zig");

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
        _ = try session.tree.append(.public, "", .user, text, false);
    }

    pub fn appendAssistant(self: *SessionStore, session: *Session, text: []const u8) history.Error!void {
        _ = self;
        _ = try session.tree.append(.public, "", .assistant, text, false);
    }

    pub fn appendPlayer(self: *SessionStore, session: *Session, reader_id: []const u8, text: []const u8) history.Error!void {
        _ = self;
        _ = try session.tree.append(.player, reader_id, .user, text, false);
    }

    pub fn checkpoint(self: *SessionStore, session: *Session) void {
        _ = self;
        session.tree.markCheckpoint();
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
        const path = try session.tree.activePath(allocator);
        defer allocator.free(path);
        var collected: std.ArrayList(ports.ChatTurn) = .empty;
        errdefer collected.deinit(allocator);
        for (path) |id| {
            const node = findNode(&session.tree, id) orelse continue;
            for (node.entries.items) |entry| {
                if (!visibleTo(entry, reader_id)) continue;
                try collected.append(allocator, .{ .role = entry.role, .content = entry.text });
            }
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
        _ = try session.tree.append(.gm, "", .assistant, text, false);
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

    pub fn encodeHistory(self: *SessionStore, allocator: Allocator) Allocator.Error![]u8 {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(allocator);
        var it = self.sessions.iterator();
        while (it.next()) |entry| {
            const encoded = try entry.value_ptr.*.tree.encode(allocator, entry.value_ptr.*.key);
            defer allocator.free(encoded);
            try out.appendSlice(allocator, encoded);
        }
        return out.toOwnedSlice(allocator);
    }

    pub fn exportBiography(self: *SessionStore, session: *const Session, allocator: Allocator) Allocator.Error![]u8 {
        _ = self;
        const path = try session.tree.activePath(allocator);
        defer allocator.free(path);
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(allocator);
        for (path) |id| {
            const node = findNode(&session.tree, id) orelse continue;
            for (node.entries.items) |entry| {
                if (entry.visibility == .gm) continue;
                try out.appendSlice(allocator, entry.text);
                try out.append(allocator, '\n');
            }
        }
        return out.toOwnedSlice(allocator);
    }

    pub fn viewHistory(self: *SessionStore, session: *const Session, allocator: Allocator) Allocator.Error![]u8 {
        _ = self;
        const path = try session.tree.activePath(allocator);
        defer allocator.free(path);
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(allocator);
        for (path) |id| {
            const node = findNode(&session.tree, id) orelse continue;
            if (!node.checkpoint) continue;
            try out.print(allocator, "{d} ", .{node.id});
        }
        if (out.items.len == 0) try out.appendSlice(allocator, "none");
        return out.toOwnedSlice(allocator);
    }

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
            for (session.tree.nodes.items) |node| {
                for (node.entries.items) |item| {
                    const tag: []const u8 = switch (item.visibility) {
                        .gm => "M ",
                        .player => "P ",
                        .public => if (item.role == .user) "U " else "A ",
                    };
                    try out.appendSlice(allocator, tag);
                    try appendEscaped(allocator, &out, item.text);
                    try out.append(allocator, '\n');
                }
            }
        }
        return out.toOwnedSlice(allocator);
    }

    pub fn load(self: *SessionStore, bytes: []const u8) history.Error!void {
        var current: ?*Session = null;
        var lines = std.mem.splitScalar(u8, bytes, '\n');
        while (lines.next()) |line| {
            if (line.len < 2) continue;
            const payload = try unescape(self.allocator, line[2..]);
            defer self.allocator.free(payload);
            switch (line[0]) {
                'S' => current = try self.open(payload),
                'G' => if (current) |session| try self.recordActiveGame(session, payload),
                'U' => if (current) |session| try self.appendUser(session, payload),
                'A' => if (current) |session| try self.appendAssistant(session, payload),
                'M' => if (current) |session| {
                    _ = session.tree.append(.gm, "", .assistant, payload, false) catch |err| switch (err) {
                        error.TooManyChildren => {},
                        else => |e| return e,
                    };
                },
                'P' => if (current) |session| try self.appendPlayer(session, "", payload),
                else => {},
            }
        }
    }
};

fn findNode(tree: *const history.Tree, id: u64) ?*const history.Node {
    for (tree.nodes.items) |*node| {
        if (node.id == id) return node;
    }
    return null;
}

fn visibleTo(entry: history.Entry, reader_id: []const u8) bool {
    return switch (entry.visibility) {
        .public => true,
        .gm => false,
        .player => reader_id.len == 0 or std.mem.eql(u8, entry.reader_id, reader_id),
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
