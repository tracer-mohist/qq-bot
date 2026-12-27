//! Single-writer TRPG game aggregate owned by the application.
//!
//! The deterministic mock engine decides resolution. The model may interpret
//! and narrate, but a committed round is persisted before narration.

const std = @import("std");
const Allocator = std.mem.Allocator;
const ports = @import("../ports.zig");
const clock_mod = @import("../runtime/clock.zig");

pub const Phase = enum {
    lobby,
    character_creation,
    prologue,
    action_collection,
    resolution,
    narration,
    ending,
};

pub const Player = struct {
    id: []u8,
    departed: bool = false,
};

pub const Action = struct {
    player_id: []u8,
    text: []u8,
};

pub const Game = struct {
    key: []u8,
    channel_key: []u8,
    scenario_id: []u8,
    scene_id: []u8,
    host_id: []u8,
    phase: Phase = .lobby,
    paused: bool = false,
    players: std.ArrayList(Player) = .empty,
    actions: std.ArrayList(Action) = .empty,
    deadline_ms: i64 = 0,
    committed: bool = false,
    last_resolution: []u8,
    recorded_narration: []u8,
    recorded_roll: u32 = 0,
    model_calls: u8 = 0,
    round_id: u32 = 0,

    pub fn deinit(self: *Game, allocator: Allocator) void {
        allocator.free(self.key);
        allocator.free(self.channel_key);
        allocator.free(self.scenario_id);
        allocator.free(self.scene_id);
        allocator.free(self.host_id);
        allocator.free(self.last_resolution);
        allocator.free(self.recorded_narration);
        for (self.players.items) |player| allocator.free(player.id);
        self.players.deinit(allocator);
        for (self.actions.items) |action| {
            allocator.free(action.player_id);
            allocator.free(action.text);
        }
        self.actions.deinit(allocator);
        self.* = undefined;
    }
};

pub const Store = struct {
    allocator: Allocator,
    games: std.StringHashMap(*Game),
    prng: std.Random.DefaultPrng,
    next_game: u32 = 1,
    action_timeout_ms: u32,
    action_char_limit: u32,

    pub fn init(allocator: Allocator, seed: u64, action_timeout_ms: u32, action_char_limit: u32) Store {
        return .{
            .allocator = allocator,
            .games = std.StringHashMap(*Game).init(allocator),
            .prng = std.Random.DefaultPrng.init(seed),
            .action_timeout_ms = action_timeout_ms,
            .action_char_limit = action_char_limit,
        };
    }

    pub fn deinit(self: *Store) void {
        var it = self.games.iterator();
        while (it.next()) |entry| {
            entry.value_ptr.*.deinit(self.allocator);
            self.allocator.destroy(entry.value_ptr.*);
        }
        self.games.deinit();
        self.* = undefined;
    }

    pub fn gameKey(allocator: Allocator, message: ports.InboundMessage) Allocator.Error![]u8 {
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

    pub fn get(self: *Store, key: []const u8) ?*Game {
        return self.games.get(key);
    }

    pub fn start(
        self: *Store,
        key: []const u8,
        scenario_id: []const u8,
        host_id: []const u8,
        start_scene: []const u8,
    ) Allocator.Error!*Game {
        const game_id = try std.fmt.allocPrint(self.allocator, "game-{d}", .{self.next_game});
        self.next_game += 1;
        const game = try self.allocator.create(Game);
        errdefer {
            self.allocator.free(game_id);
            self.allocator.destroy(game);
        }
        game.* = .{
            .key = game_id,
            .channel_key = try self.allocator.dupe(u8, key),
            .scenario_id = try self.allocator.dupe(u8, scenario_id),
            .scene_id = try self.allocator.dupe(u8, start_scene),
            .host_id = try self.allocator.dupe(u8, host_id),
            .last_resolution = try self.allocator.dupe(u8, ""),
            .recorded_narration = try self.allocator.dupe(u8, ""),
            .phase = .lobby,
        };
        try game.players.append(self.allocator, .{ .id = try self.allocator.dupe(u8, host_id) });
        try self.games.put(game.key, game);
        return game;
    }

    pub fn getByChannel(self: *Store, channel_key: []const u8, active_game_id: ?[]const u8) ?*Game {
        if (active_game_id) |id| {
            if (self.games.get(id)) |game| return game;
        }
        var it = self.games.iterator();
        while (it.next()) |entry| {
            const game = entry.value_ptr.*;
            if (!game.paused and std.mem.eql(u8, game.channel_key, channel_key)) return game;
        }
        return null;
    }

    pub fn pause(game: *Game) void {
        game.paused = true;
    }

    pub fn join(self: *Store, game: *Game, player_id: []const u8) Allocator.Error!bool {
        if (findPlayer(game, player_id)) |player| {
            player.departed = false;
            return true;
        }
        if (game.phase != .lobby and game.phase != .character_creation) return false;
        try game.players.append(self.allocator, .{ .id = try self.allocator.dupe(u8, player_id) });
        return true;
    }

    pub fn begin(self: *Store, game: *Game, clock: clock_mod.Clock) bool {
        if (game.phase != .lobby and game.phase != .character_creation and game.phase != .prologue) return false;
        game.phase = .action_collection;
        game.deadline_ms = clock.nowMs() + self.action_timeout_ms;
        game.committed = false;
        game.model_calls = 0;
        game.round_id += 1;
        game.paused = false;
        clearActions(self.allocator, game);
        return true;
    }

    pub fn submitAction(self: *Store, game: *Game, player_id: []const u8, text: []const u8, clock: clock_mod.Clock) !enum { accepted, late, too_long, not_collecting, unknown_player } {
        if (game.paused or game.phase != .action_collection or game.committed) return .not_collecting;
        if (clock.nowMs() >= game.deadline_ms) return .late;
        if (text.len > self.action_char_limit) return .too_long;
        const player = findPlayer(game, player_id) orelse return .unknown_player;
        if (player.departed) return .unknown_player;
        for (game.actions.items) |*action| {
            if (std.mem.eql(u8, action.player_id, player_id)) {
                self.allocator.free(action.text);
                action.text = try self.allocator.dupe(u8, text);
                return .accepted;
            }
        }
        try game.actions.append(self.allocator, .{
            .player_id = try self.allocator.dupe(u8, player_id),
            .text = try self.allocator.dupe(u8, text),
        });
        return .accepted;
    }

    pub fn allSubmitted(game: *const Game) bool {
        var active: usize = 0;
        for (game.players.items) |player| {
            if (!player.departed) active += 1;
        }
        return active > 0 and game.actions.items.len >= active;
    }

    pub fn timeoutDue(game: *const Game, clock: clock_mod.Clock) bool {
        return game.phase == .action_collection and !game.committed and clock.nowMs() >= game.deadline_ms;
    }

    pub fn resolve(self: *Store, game: *Game, engines: ports.Engines) Allocator.Error!void {
        game.phase = .resolution;
        const roll_value = 1 + (self.prng.next() % 100);
        game.recorded_roll = @intCast(roll_value);
        const roll = try std.fmt.allocPrint(self.allocator, "1d100={d}", .{roll_value});
        defer self.allocator.free(roll);
        _ = engines;
        var summary: std.ArrayList(u8) = .empty;
        errdefer summary.deinit(self.allocator);
        try summary.appendSlice(self.allocator, "resolved ");
        try summary.appendSlice(self.allocator, roll);
        for (game.actions.items) |action| {
            try summary.appendSlice(self.allocator, " | ");
            try summary.appendSlice(self.allocator, action.player_id);
            try summary.appendSlice(self.allocator, ":");
            try summary.appendSlice(self.allocator, action.text);
        }
        self.allocator.free(game.last_resolution);
        game.last_resolution = try summary.toOwnedSlice(self.allocator);
        game.committed = true;
        game.phase = .narration;
    }

    pub fn applyRecorded(self: *Store, game: *Game, resolution: []const u8, roll: u32) Allocator.Error!void {
        self.allocator.free(game.last_resolution);
        game.last_resolution = try self.allocator.dupe(u8, resolution);
        game.recorded_roll = roll;
        game.committed = true;
        game.phase = .narration;
    }

    pub fn interpret(self: *Store, game: *Game, model: ports.Model) Allocator.Error!void {
        if (game.model_calls >= 1) return;
        game.model_calls += 1;
        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(self.allocator);
        for (game.actions.items) |action| {
            try buf.appendSlice(self.allocator, action.player_id);
            try buf.append(self.allocator, ':');
            try buf.appendSlice(self.allocator, action.text);
            try buf.append(self.allocator, '\n');
        }
        const interpreted = model.complete(self.allocator, .{
            .system_text = "Return typed action proposals only.",
            .messages = &.{.{ .role = .user, .content = buf.items }},
        }) catch return;
        self.allocator.free(interpreted);
    }

    pub fn narrate(self: *Store, game: *Game, engines: ports.Engines, model: ports.Model) Allocator.Error![]u8 {
        if (game.model_calls < 2) {
            game.model_calls += 1;
            if (game.recorded_narration.len > 0) {
                game.phase = .action_collection;
                game.committed = false;
                game.deadline_ms = 0;
                clearActions(self.allocator, game);
                return self.allocator.dupe(u8, game.recorded_narration);
            }
            const narrated = model.complete(self.allocator, .{
                .system_text = "Narrate only the committed result.",
                .messages = &.{.{ .role = .user, .content = game.last_resolution }},
            }) catch null;
            if (narrated) |text| {
                defer self.allocator.free(text);
                if (text.len > 0) {
                    self.allocator.free(game.recorded_narration);
                    game.recorded_narration = try self.allocator.dupe(u8, text);
                    game.phase = .action_collection;
                    game.committed = false;
                    game.deadline_ms = 0;
                    clearActions(self.allocator, game);
                    return self.allocator.dupe(u8, text);
                }
            }
        }
        var result = try engines.narrative.advance(self.allocator, .{
            .scenario_id = game.scenario_id,
            .scene_id = game.scene_id,
            .player_text = game.last_resolution,
            .last_roll = game.last_resolution,
        });
        defer result.deinit(self.allocator);
        self.allocator.free(game.scene_id);
        game.scene_id = try self.allocator.dupe(u8, result.scene_id);
        self.allocator.free(game.recorded_narration);
        game.recorded_narration = try self.allocator.dupe(u8, result.reply);
        game.phase = .action_collection;
        game.committed = false;
        clearActions(self.allocator, game);
        return self.allocator.dupe(u8, result.reply);
    }

    pub fn forkFrom(self: *Store, original: *Game, host_id: []const u8) Allocator.Error!*Game {
        original.paused = true;
        const forked = try self.start(original.channel_key, original.scenario_id, host_id, original.scene_id);
        forked.phase = original.phase;
        return forked;
    }

    pub fn depart(self: *Store, game: *Game, player_id: []const u8) void {
        if (findPlayer(game, player_id)) |player| player.departed = true;
        if (std.mem.eql(u8, game.host_id, player_id)) self.transferHostToNext(game);
        if (activeCount(game) == 0) game.phase = .ending;
    }

    pub fn transferHost(self: *Store, game: *Game, actor_id: []const u8, next_host: []const u8) bool {
        if (!std.mem.eql(u8, game.host_id, actor_id)) return false;
        const player = findPlayer(game, next_host) orelse return false;
        if (player.departed) return false;
        const owned = self.allocator.dupe(u8, next_host) catch return false;
        self.allocator.free(game.host_id);
        game.host_id = owned;
        return true;
    }

    fn transferHostToNext(self: *Store, game: *Game) void {
        for (game.players.items) |player| {
            if (!player.departed) {
                const owned = self.allocator.dupe(u8, player.id) catch return;
                self.allocator.free(game.host_id);
                game.host_id = owned;
                return;
            }
        }
    }
};

fn findPlayer(game: *Game, player_id: []const u8) ?*Player {
    for (game.players.items) |*player| {
        if (std.mem.eql(u8, player.id, player_id)) return player;
    }
    return null;
}

fn activeCount(game: *const Game) usize {
    var count: usize = 0;
    for (game.players.items) |player| {
        if (!player.departed) count += 1;
    }
    return count;
}

fn clearActions(allocator: Allocator, game: *Game) void {
    for (game.actions.items) |action| {
        allocator.free(action.player_id);
        allocator.free(action.text);
    }
    game.actions.clearRetainingCapacity();
}

test "C2C and group game keys stay isolated" {
    const c2c = try Store.gameKey(std.testing.allocator, .{
        .kind = .c2c,
        .message_id = "m",
        .content = "x",
        .user_openid = "same",
    });
    defer std.testing.allocator.free(c2c);
    const group = try Store.gameKey(std.testing.allocator, .{
        .kind = .group,
        .message_id = "m",
        .content = "x",
        .group_openid = "same",
        .member_openid = "mem",
    });
    defer std.testing.allocator.free(group);
    try std.testing.expect(!std.mem.eql(u8, c2c, group));
}

test "timeout rejects a late action" {
    var store = Store.init(std.testing.allocator, 1, 60_000, 80);
    defer store.deinit();
    const game = try store.start("group:g1", "lantern", "host", "gate");
    var clock = clock_mod.ManualClock{};
    try std.testing.expect(store.begin(game, clock.clock()));
    clock.advance(60_000);
    const result = try store.submitAction(game, "host", "open the gate", clock.clock());
    try std.testing.expect(result == .late);
}

test "host transfer and departure" {
    var store = Store.init(std.testing.allocator, 1, 60_000, 80);
    defer store.deinit();
    const game = try store.start("group:g1", "lantern", "host", "gate");
    try std.testing.expect(try store.join(game, "p2"));
    try std.testing.expect(store.transferHost(game, "host", "p2"));
    try std.testing.expectEqualStrings("p2", game.host_id);
    store.depart(game, "p2");
    try std.testing.expectEqualStrings("host", game.host_id);
}
