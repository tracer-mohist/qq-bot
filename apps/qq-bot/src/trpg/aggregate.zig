//! Single-writer TRPG game aggregate owned by the application.
//!
//! `packages/trpg-core` decides dice and checks. The model may narrate
//! a committed round, and that round is persisted before narration.

const std = @import("std");
const Allocator = std.mem.Allocator;
const ports = @import("../ports.zig");
const clock_mod = @import("../runtime/clock.zig");
const trpg_core = @import("trpg_core");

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
    rules: trpg_core.Game,
    retired_rules: ?trpg_core.Game = null,
    rule_defs: [trpg_core.session.max_characters]trpg_core.CharacterDef = undefined,
    rule_def_len: u8 = 0,

    pub fn deinit(self: *Game, allocator: Allocator) void {
        if (self.retired_rules) |*retired| retired.deinit();
        self.rules.deinit();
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
    next_game: u32 = 1,
    action_timeout_ms: u32,
    action_char_limit: u32,
    seed: u64,
    table_rules: trpg_core.Game,

    pub fn init(allocator: Allocator, seed: u64, action_timeout_ms: u32, action_char_limit: u32) Store {
        return .{
            .allocator = allocator,
            .games = std.StringHashMap(*Game).init(allocator),
            .action_timeout_ms = action_timeout_ms,
            .action_char_limit = action_char_limit,
            .seed = seed,
            .table_rules = @import("decide.zig").initTableRules(allocator, seed),
        };
    }

    pub fn deinit(self: *Store) void {
        var it = self.games.iterator();
        while (it.next()) |entry| {
            entry.value_ptr.*.deinit(self.allocator);
            self.allocator.destroy(entry.value_ptr.*);
        }
        self.games.deinit();
        self.table_rules.deinit();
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
    ) !*Game {
        if (!@import("decide.zig").characterIdOk(host_id)) return error.InvalidCharacterId;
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
            .rules = @import("decide.zig").initRules(self.allocator, self.seed +% self.next_game),
        };
        errdefer game.rules.deinit();
        try game.players.append(self.allocator, .{ .id = try self.allocator.dupe(u8, host_id) });
        try @import("decide.zig").bindCatalog(game);
        try self.games.put(game.key, game);
        return game;
    }

    pub fn getByChannel(self: *Store, channel_key: []const u8, active_game_id: ?[]const u8) ?*Game {
        if (active_game_id) |id| {
            if (self.games.get(id)) |game| {
                if (std.mem.eql(u8, game.channel_key, channel_key)) return game;
            }
        }
        var it = self.games.iterator();
        while (it.next()) |entry| {
            const game = entry.value_ptr.*;
            if (!game.paused and std.mem.eql(u8, game.channel_key, channel_key)) return game;
        }
        return null;
    }

    pub const JoinResult = enum { joined, closed, full, invalid_id };

    pub fn join(self: *Store, game: *Game, player_id: []const u8) Allocator.Error!JoinResult {
        if (!@import("decide.zig").characterIdOk(player_id)) return .invalid_id;
        if (findPlayer(game, player_id)) |player| {
            player.departed = false;
            return .joined;
        }
        if (game.phase != .lobby and game.phase != .character_creation) return .closed;
        if (game.players.items.len >= trpg_core.session.max_characters) return .full;
        try game.players.append(self.allocator, .{ .id = try self.allocator.dupe(u8, player_id) });
        @import("decide.zig").bindCatalog(game) catch |err| switch (err) {
            error.CharacterCapacity, error.InvalidCharacterId => unreachable,
        };
        return .joined;
    }

    pub fn begin(self: *Store, game: *Game, clock: clock_mod.Clock) !bool {
        if (game.phase != .lobby and game.phase != .character_creation and game.phase != .prologue) return false;
        try @import("decide.zig").prepareGame(game, clock);
        @import("decide.zig").releaseRetiredRules(game);
        try clearRecordedNarration(self.allocator, game);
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
                const owned = try self.allocator.dupe(u8, text);
                const previous = action.text;
                action.text = owned;
                self.allocator.free(previous);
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

    pub fn roundDue(game: *const Game, clock: clock_mod.Clock) bool {
        if (game.paused) return false;
        if (game.committed and (game.phase == .resolution or game.phase == .narration)) return true;
        return game.phase == .action_collection and !game.committed and clock.nowMs() >= game.deadline_ms;
    }

    pub fn dueOnChannel(self: *Store, channel_key: []const u8, active_game_id: ?[]const u8, clock: clock_mod.Clock) ?*Game {
        if (self.getByChannel(channel_key, active_game_id)) |game| {
            if (roundDue(game, clock)) return game;
        }
        return null;
    }

    pub fn resolve(self: *Store, game: *Game, clock: clock_mod.Clock) !void {
        const saved_phase = game.phase;
        const saved_committed = game.committed;
        const saved_roll = game.recorded_roll;
        const saved_narration = game.recorded_narration;
        const saved_resolution = game.last_resolution;
        const saved_rules_phase = game.rules.phase;
        const saved_rng = game.rules.rngState();
        const saved_tool_name = game.rules.last_tool_name;
        const saved_tool_payload = game.rules.last_tool_payload;
        const saved_roll_expr = game.rules.last_roll_expr;
        const saved_last_roll = game.rules.last_roll;
        const saved_actor_len = game.rules.actor_len;
        const saved_actors = game.rules.actors;
        const saved_closed = game.rules.collection_closed;
        self.commitResolvedRound(game, clock) catch |err| {
            game.phase = saved_phase;
            game.committed = saved_committed;
            game.recorded_roll = saved_roll;
            if (game.recorded_narration.ptr != saved_narration.ptr) {
                self.allocator.free(game.recorded_narration);
                game.recorded_narration = saved_narration;
            }
            if (game.last_resolution.ptr != saved_resolution.ptr) {
                self.allocator.free(game.last_resolution);
                game.last_resolution = saved_resolution;
            }
            if (game.retired_rules) |previous| {
                game.rules.deinit();
                game.rules = previous;
                game.retired_rules = null;
            } else {
                game.rules.phase = saved_rules_phase;
                game.rules.restoreRng(saved_rng);
                game.rules.actor_len = saved_actor_len;
                game.rules.actors = saved_actors;
                game.rules.last_roll = saved_last_roll;
                game.rules.last_tool_name = saved_tool_name;
                game.rules.last_tool_payload = saved_tool_payload;
                game.rules.last_roll_expr = saved_roll_expr;
            }
            game.rules.collection_closed = saved_closed;
            game.rules.catalog.characters = game.rule_defs[0..game.rule_def_len];
            return err;
        };
        if (game.recorded_narration.ptr != saved_narration.ptr) {
            self.allocator.free(saved_narration);
        }
        @import("decide.zig").releaseRetiredRules(game);
    }

    fn commitResolvedRound(self: *Store, game: *Game, clock: clock_mod.Clock) !void {
        try replaceRecordedNarration(self.allocator, game, false);
        game.phase = .resolution;
        _ = try @import("decide.zig").commitRound(self, game, clock);
        var summary: std.ArrayList(u8) = .empty;
        errdefer summary.deinit(self.allocator);
        try summary.appendSlice(self.allocator, "resolved ");
        try summary.appendSlice(self.allocator, game.rules.last_tool_payload);
        for (game.actions.items) |action| {
            try summary.appendSlice(self.allocator, " | ");
            try summary.appendSlice(self.allocator, action.player_id);
            try summary.appendSlice(self.allocator, ":");
            try summary.appendSlice(self.allocator, action.text);
        }
        const resolved = try summary.toOwnedSlice(self.allocator);
        self.allocator.free(game.last_resolution);
        game.last_resolution = resolved;
        game.committed = true;
        game.phase = .narration;
    }

    pub fn narrate(self: *Store, game: *Game, engines: ports.Engines, model: ports.Model) Allocator.Error![]u8 {
        if (game.recorded_narration.len > 0) {
            return self.allocator.dupe(u8, game.recorded_narration);
        }
        if (game.model_calls < 2) {
            game.model_calls += 1;
            const narrated = model.complete(self.allocator, .{
                .system_text = "Narrate only the committed result.",
                .messages = &.{.{ .role = .user, .content = game.last_resolution }},
            }) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => null,
            };
            if (narrated) |text| {
                defer self.allocator.free(text);
                if (text.len > 0) {
                    const owned = try self.allocator.dupe(u8, text);
                    const previous = game.recorded_narration;
                    game.recorded_narration = owned;
                    self.allocator.free(previous);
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
        const scene = try self.allocator.dupe(u8, result.scene_id);
        const previous_scene = game.scene_id;
        game.scene_id = scene;
        self.allocator.free(previous_scene);
        const narration = try self.allocator.dupe(u8, result.reply);
        const previous_narration = game.recorded_narration;
        game.recorded_narration = narration;
        self.allocator.free(previous_narration);
        return self.allocator.dupe(u8, result.reply);
    }

    pub fn openLiveCollection(self: *Store, game: *Game, clock: clock_mod.Clock) void {
        game.phase = .action_collection;
        game.committed = false;
        game.model_calls = 0;
        game.round_id += 1;
        game.deadline_ms = clock.nowMs() + self.action_timeout_ms;
        clearActions(self.allocator, game);
    }

    pub fn forkFrom(self: *Store, original: *Game, host_id: []const u8, clock: clock_mod.Clock) !*Game {
        if (original.committed or original.phase == .resolution or original.phase == .narration) {
            return error.PendingRound;
        }
        const forked = try self.start(original.channel_key, original.scenario_id, host_id, original.scene_id);
        forked.phase = original.phase;
        if (forked.phase == .action_collection) {
            forked.round_id = if (original.round_id == 0) 1 else original.round_id;
            forked.deadline_ms = clock.nowMs() + self.action_timeout_ms;
        }
        original.paused = true;
        return forked;
    }

    pub fn depart(self: *Store, game: *Game, player_id: []const u8) Allocator.Error!void {
        if (findPlayer(game, player_id)) |player| player.departed = true;
        if (std.mem.eql(u8, game.host_id, player_id)) try self.transferHostToNext(game);
        if (activeCount(game) == 0) game.phase = .ending;
    }

    pub fn transferHost(self: *Store, game: *Game, actor_id: []const u8, next_host: []const u8) Allocator.Error!bool {
        if (!std.mem.eql(u8, game.host_id, actor_id)) return false;
        const player = findPlayer(game, next_host) orelse return false;
        if (player.departed) return false;
        const owned = try self.allocator.dupe(u8, next_host);
        const previous = game.host_id;
        game.host_id = owned;
        self.allocator.free(previous);
        return true;
    }

    pub fn encode(self: *Store, allocator: Allocator) Allocator.Error![]u8 {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(allocator);
        try out.print(allocator, "P {d} {d}\n", .{ self.seed, self.next_game });
        var it = self.games.iterator();
        while (it.next()) |entry| {
            const game = entry.value_ptr.*;
            try out.appendSlice(allocator, "G ");
            try appendField(allocator, &out, game.key);
            try appendField(allocator, &out, game.channel_key);
            try appendField(allocator, &out, game.scenario_id);
            try appendField(allocator, &out, game.scene_id);
            try appendField(allocator, &out, game.host_id);
            try out.print(allocator, "{s} {d} {d} {d} {d} {d} {d}\t", .{
                @tagName(game.phase),
                @intFromBool(game.paused),
                game.deadline_ms,
                @intFromBool(game.committed),
                game.recorded_roll,
                game.model_calls,
                game.round_id,
            });
            try appendField(allocator, &out, game.last_resolution);
            try appendEscaped(allocator, &out, game.recorded_narration);
            try out.append(allocator, '\n');
            try encodeRules(allocator, &out, "R ", game.key, &game.rules);
            for (game.players.items) |player| {
                try out.appendSlice(allocator, "Y ");
                try appendField(allocator, &out, game.key);
                try appendField(allocator, &out, player.id);
                try out.print(allocator, "{d}\n", .{@intFromBool(player.departed)});
            }
            for (game.actions.items) |action| {
                try out.appendSlice(allocator, "A ");
                try appendField(allocator, &out, game.key);
                try appendField(allocator, &out, action.player_id);
                try appendEscaped(allocator, &out, action.text);
                try out.append(allocator, '\n');
            }
        }
        try encodeRules(allocator, &out, "T ", "", &self.table_rules);
        return out.toOwnedSlice(allocator);
    }

    pub fn load(self: *Store, bytes: []const u8) !void {
        var pending_rules: std.ArrayList([]u8) = .empty;
        defer {
            for (pending_rules.items) |line| self.allocator.free(line);
            pending_rules.deinit(self.allocator);
        }
        var lines = std.mem.splitScalar(u8, bytes, '\n');
        while (lines.next()) |line| {
            if (line.len == 0) continue;
            if (line.len < 2) return error.CorruptGameSnapshot;
            if (std.mem.startsWith(u8, line, "P ")) {
                try self.loadPrng(line[2..]);
                continue;
            }
            if (std.mem.startsWith(u8, line, "G ")) {
                try self.loadGame(line[2..]);
                continue;
            }
            if (std.mem.startsWith(u8, line, "R ")) {
                try pending_rules.append(self.allocator, try self.allocator.dupe(u8, line[2..]));
                continue;
            }
            if (std.mem.startsWith(u8, line, "T ")) {
                try self.loadRules(line[2..], true);
                continue;
            }
            if (std.mem.startsWith(u8, line, "Y ")) {
                try self.loadPlayer(line[2..]);
                continue;
            }
            if (std.mem.startsWith(u8, line, "A ")) {
                try self.loadAction(line[2..]);
                continue;
            }
            return error.CorruptGameSnapshot;
        }
        var games = self.games.iterator();
        while (games.next()) |entry| {
            @import("decide.zig").bindCatalog(entry.value_ptr.*) catch return error.CorruptGameSnapshot;
        }
        for (pending_rules.items) |pending| {
            try self.loadRules(pending, false);
        }
    }

    fn loadPrng(self: *Store, line: []const u8) !void {
        var parts = std.mem.splitScalar(u8, line, ' ');
        self.seed = try parseIntField(u64, try requireField(&parts));
        self.next_game = try parseIntField(u32, try requireField(&parts));
        try requireEnd(&parts);
    }

    fn loadGame(self: *Store, line: []const u8) !void {
        var fields = std.mem.splitScalar(u8, line, '\t');
        const key = try unescape(self.allocator, try requireField(&fields));
        errdefer self.allocator.free(key);
        const channel = try unescape(self.allocator, try requireField(&fields));
        errdefer self.allocator.free(channel);
        const scenario = try unescape(self.allocator, try requireField(&fields));
        errdefer self.allocator.free(scenario);
        const scene = try unescape(self.allocator, try requireField(&fields));
        errdefer self.allocator.free(scene);
        const host = try unescape(self.allocator, try requireField(&fields));
        errdefer self.allocator.free(host);
        const meta = try requireField(&fields);
        const resolution = try unescape(self.allocator, try requireField(&fields));
        errdefer self.allocator.free(resolution);
        const narration = try unescape(self.allocator, try requireField(&fields));
        errdefer self.allocator.free(narration);
        try requireEnd(&fields);
        var parts = std.mem.splitScalar(u8, meta, ' ');
        const phase = std.meta.stringToEnum(Phase, try requireField(&parts)) orelse return error.CorruptGameSnapshot;
        const paused = try parseFlag(try requireField(&parts));
        const deadline = try parseIntField(i64, try requireField(&parts));
        const committed = try parseFlag(try requireField(&parts));
        const roll = try parseIntField(u32, try requireField(&parts));
        const model_calls = try parseIntField(u8, try requireField(&parts));
        const round_id = try parseIntField(u32, try requireField(&parts));
        try requireEnd(&parts);
        if (self.games.contains(key)) return error.CorruptGameSnapshot;
        const game = try self.allocator.create(Game);
        errdefer self.allocator.destroy(game);
        game.* = .{
            .key = key,
            .channel_key = channel,
            .scenario_id = scenario,
            .scene_id = scene,
            .host_id = host,
            .phase = phase,
            .paused = paused,
            .deadline_ms = deadline,
            .committed = committed,
            .last_resolution = resolution,
            .recorded_narration = narration,
            .recorded_roll = roll,
            .model_calls = model_calls,
            .round_id = round_id,
            .rules = @import("decide.zig").initRules(self.allocator, self.seed +% self.next_game),
        };
        errdefer game.rules.deinit();
        try self.games.put(game.key, game);
    }

    fn loadPlayer(self: *Store, line: []const u8) !void {
        var fields = std.mem.splitScalar(u8, line, '\t');
        const game_id = try unescape(self.allocator, try requireField(&fields));
        defer self.allocator.free(game_id);
        const player_id = try unescape(self.allocator, try requireField(&fields));
        defer self.allocator.free(player_id);
        const departed = try parseFlag(try requireField(&fields));
        try requireEnd(&fields);
        const game = self.games.get(game_id) orelse return error.CorruptGameSnapshot;
        if (findPlayer(game, player_id) != null) return error.CorruptGameSnapshot;
        if (!@import("decide.zig").characterIdOk(player_id)) return error.CorruptGameSnapshot;
        if (game.players.items.len >= trpg_core.session.max_characters) return error.CorruptGameSnapshot;
        try game.players.append(self.allocator, .{
            .id = try self.allocator.dupe(u8, player_id),
            .departed = departed,
        });
    }

    fn loadAction(self: *Store, line: []const u8) !void {
        var fields = std.mem.splitScalar(u8, line, '\t');
        const game_id = try unescape(self.allocator, try requireField(&fields));
        defer self.allocator.free(game_id);
        const player_id = try unescape(self.allocator, try requireField(&fields));
        defer self.allocator.free(player_id);
        const text = try unescape(self.allocator, try requireField(&fields));
        defer self.allocator.free(text);
        try requireEnd(&fields);
        const game = self.games.get(game_id) orelse return error.CorruptGameSnapshot;
        if (findPlayer(game, player_id) == null) return error.CorruptGameSnapshot;
        for (game.actions.items) |action| {
            if (std.mem.eql(u8, action.player_id, player_id)) return error.CorruptGameSnapshot;
        }
        try game.actions.append(self.allocator, .{
            .player_id = try self.allocator.dupe(u8, player_id),
            .text = try self.allocator.dupe(u8, text),
        });
    }

    fn loadRules(self: *Store, line: []const u8, table: bool) !void {
        var fields = std.mem.splitScalar(u8, line, '\t');
        const key = if (table) "" else try unescape(self.allocator, try requireField(&fields));
        defer if (!table) self.allocator.free(key);
        const meta = try requireField(&fields);
        const tool_name = try unescape(self.allocator, try requireField(&fields));
        defer self.allocator.free(tool_name);
        const tool_payload = try unescape(self.allocator, try requireField(&fields));
        defer self.allocator.free(tool_payload);
        const roll_expr = try unescape(self.allocator, try requireField(&fields));
        defer self.allocator.free(roll_expr);
        const roll_total_text = try requireField(&fields);
        try requireEnd(&fields);
        const roll_total: ?i32 = if (roll_total_text.len == 0) null else try parseIntField(i32, roll_total_text);
        var parts = std.mem.splitScalar(u8, meta, ' ');
        const phase = try requireField(&parts);
        if (std.meta.stringToEnum(trpg_core.Phase, phase) == null) return error.CorruptGameSnapshot;
        var rng_state = trpg_core.RngState{ .s = .{ 0, 0, 0, 0 } };
        rng_state.s[0] = try parseIntField(u64, try requireField(&parts));
        rng_state.s[1] = try parseIntField(u64, try requireField(&parts));
        rng_state.s[2] = try parseIntField(u64, try requireField(&parts));
        rng_state.s[3] = try parseIntField(u64, try requireField(&parts));
        try requireEnd(&parts);
        if (table) {
            try @import("decide.zig").restoreRules(&self.table_rules, phase, rng_state, tool_name, tool_payload, roll_expr, roll_total, &.{});
            return;
        }
        const game = self.games.get(key) orelse return error.CorruptGameSnapshot;
        @import("decide.zig").bindCatalog(game) catch return error.CorruptGameSnapshot;
        try @import("decide.zig").restoreRules(&game.rules, phase, rng_state, tool_name, tool_payload, roll_expr, roll_total, game.players.items);
    }

    fn transferHostToNext(self: *Store, game: *Game) Allocator.Error!void {
        for (game.players.items) |player| {
            if (!player.departed) {
                const owned = try self.allocator.dupe(u8, player.id);
                const previous = game.host_id;
                game.host_id = owned;
                self.allocator.free(previous);
                return;
            }
        }
    }
};

fn appendField(allocator: Allocator, out: *std.ArrayList(u8), text: []const u8) Allocator.Error!void {
    try appendEscaped(allocator, out, text);
    try out.append(allocator, '\t');
}

fn appendEscaped(allocator: Allocator, out: *std.ArrayList(u8), text: []const u8) Allocator.Error!void {
    for (text) |c| {
        switch (c) {
            '\\' => try out.appendSlice(allocator, "\\\\"),
            '\n' => try out.appendSlice(allocator, "\\n"),
            '\t' => try out.appendSlice(allocator, "\\t"),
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
            try out.append(allocator, if (text[i] == 'n') '\n' else if (text[i] == 't') '\t' else text[i]);
        } else {
            try out.append(allocator, text[i]);
        }
    }
    return out.toOwnedSlice(allocator);
}

fn requireField(fields: anytype) error{CorruptGameSnapshot}![]const u8 {
    return fields.next() orelse error.CorruptGameSnapshot;
}

fn requireEnd(fields: anytype) error{CorruptGameSnapshot}!void {
    if (fields.next() != null) return error.CorruptGameSnapshot;
}

fn parseIntField(comptime T: type, text: []const u8) error{CorruptGameSnapshot}!T {
    return std.fmt.parseInt(T, text, 10) catch error.CorruptGameSnapshot;
}

fn parseFlag(text: []const u8) error{CorruptGameSnapshot}!bool {
    if (std.mem.eql(u8, text, "0")) return false;
    if (std.mem.eql(u8, text, "1")) return true;
    return error.CorruptGameSnapshot;
}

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

fn encodeRules(
    allocator: Allocator,
    out: *std.ArrayList(u8),
    prefix: []const u8,
    key: []const u8,
    rules: *const trpg_core.Game,
) Allocator.Error!void {
    const rng = rules.rngState();
    try out.appendSlice(allocator, prefix);
    if (key.len > 0) try appendField(allocator, out, key);
    try out.print(allocator, "{s} {d} {d} {d} {d}\t", .{
        @tagName(rules.phase),
        rng.s[0],
        rng.s[1],
        rng.s[2],
        rng.s[3],
    });
    try appendField(allocator, out, rules.last_tool_name);
    try appendField(allocator, out, rules.last_tool_payload);
    try appendField(allocator, out, rules.last_roll_expr);
    if (rules.last_roll) |rolled| {
        try out.print(allocator, "{d}", .{rolled.total});
    }
    try out.append(allocator, '\n');
}

fn clearActions(allocator: Allocator, game: *Game) void {
    for (game.actions.items) |action| {
        allocator.free(action.player_id);
        allocator.free(action.text);
    }
    game.actions.clearRetainingCapacity();
}

fn clearRecordedNarration(allocator: Allocator, game: *Game) Allocator.Error!void {
    try replaceRecordedNarration(allocator, game, true);
}

fn replaceRecordedNarration(allocator: Allocator, game: *Game, free_previous: bool) Allocator.Error!void {
    const empty = try allocator.dupe(u8, "");
    if (free_previous) allocator.free(game.recorded_narration);
    game.recorded_narration = empty;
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
    try std.testing.expect(try store.begin(game, clock.clock()));
    clock.advance(60_000);
    const result = try store.submitAction(game, "host", "open the gate", clock.clock());
    try std.testing.expect(result == .late);
}

test "host transfer and departure" {
    var store = Store.init(std.testing.allocator, 1, 60_000, 80);
    defer store.deinit();
    const game = try store.start("group:g1", "lantern", "host", "gate");
    try std.testing.expect((try store.join(game, "p2")) == .joined);
    try std.testing.expect(try store.transferHost(game, "host", "p2"));
    try std.testing.expectEqualStrings("p2", game.host_id);
    try store.depart(game, "p2");
    try std.testing.expectEqualStrings("host", game.host_id);
}

test "recorded roll survives snapshot restore" {
    var store = Store.init(std.testing.allocator, 1, 60_000, 80);
    defer store.deinit();
    const game = try store.start("group:g1", "lantern", "host", "gate");
    var clock = clock_mod.ManualClock{};
    try std.testing.expect(try store.begin(game, clock.clock()));
    _ = try store.submitAction(game, "host", "open the gate", clock.clock());
    try store.resolve(game, clock.clock());
    const roll = game.recorded_roll;
    try std.testing.expect(roll >= 1 and roll <= 100);
    try std.testing.expectEqualStrings("rules/check", game.rules.last_tool_name);
    const encoded = try store.encode(std.testing.allocator);
    defer std.testing.allocator.free(encoded);
    var restored = Store.init(std.testing.allocator, 99, 60_000, 80);
    defer restored.deinit();
    try restored.load(encoded);
    const loaded = restored.get(game.key).?;
    try std.testing.expectEqual(roll, loaded.recorded_roll);
    try std.testing.expectEqualStrings("rules/check", loaded.rules.last_tool_name);
    try std.testing.expectEqualStrings(game.rules.last_tool_payload, loaded.rules.last_tool_payload);
}

test "round resolve commits recorded_roll through persisted trpg-core apply" {
    var store = Store.init(std.testing.allocator, 1, 60_000, 80);
    defer store.deinit();
    const game = try store.start("group:g1", "lantern", "host", "gate");
    var clock = clock_mod.ManualClock{};
    try std.testing.expect(try store.begin(game, clock.clock()));
    _ = try store.submitAction(game, "host", "open the gate", clock.clock());
    try store.resolve(game, clock.clock());
    try std.testing.expectEqualStrings("rules/check", game.rules.last_tool_name);
    try std.testing.expect(game.rules.phase == .resolution);
    const eq = std.mem.lastIndexOfScalar(u8, game.rules.last_tool_payload, '=') orelse return error.TestUnexpectedResult;
    const applied = try std.fmt.parseInt(u32, game.rules.last_tool_payload[eq + 1 ..], 10);
    try std.testing.expectEqual(applied, game.recorded_roll);
}

test "roll last_roll survives snapshot restore without rerolling" {
    var store = Store.init(std.testing.allocator, 1, 60_000, 80);
    defer store.deinit();
    const game = try store.start("group:g1", "lantern", "host", "gate");
    var clock = clock_mod.ManualClock{};
    const decision = try @import("decide.zig").commitRoll(&store, game, "1d20", clock.clock());
    try std.testing.expect(decision.event == .rolled);
    @import("decide.zig").apply(game, decision.event);
    const expr = try std.testing.allocator.dupe(u8, game.rules.last_roll_expr);
    defer std.testing.allocator.free(expr);
    const total = game.rules.last_roll.?.total;
    const rng_state = game.rules.rngState();
    const encoded = try store.encode(std.testing.allocator);
    defer std.testing.allocator.free(encoded);
    var restored = Store.init(std.testing.allocator, 99, 60_000, 80);
    defer restored.deinit();
    try restored.load(encoded);
    const loaded = restored.get(game.key).?;
    try std.testing.expectEqualStrings(expr, loaded.rules.last_roll_expr);
    try std.testing.expectEqual(total, loaded.rules.last_roll.?.total);
    try std.testing.expectEqual(rng_state.s, loaded.rules.rngState().s);
    try std.testing.expectEqual(game.recorded_roll, loaded.recorded_roll);
}

const NarrateModel = struct {
    reply: []const u8 = "The lantern holds.",
    fail: ?ports.ModelError = null,

    fn model(self: *NarrateModel) ports.Model {
        return .{ .ptr = self, .completeFn = complete };
    }

    fn complete(ptr: *anyopaque, allocator: Allocator, request: ports.ChatRequest) ports.ModelError![]u8 {
        const self: *NarrateModel = @ptrCast(@alignCast(ptr));
        _ = request;
        if (self.fail) |err| return err;
        return allocator.dupe(u8, self.reply);
    }
};

fn finishNarratedRound(store: *Store, game: *Game, clock: clock_mod.Clock, model: ports.Model) ![]u8 {
    var live: @import("engine.zig").Live = .{};
    _ = try store.submitAction(game, game.host_id, "open the gate", clock);
    try store.resolve(game, clock);
    const reply = try store.narrate(game, live.engines(), model);
    store.openLiveCollection(game, clock);
    return reply;
}

test "non-empty model narration opens a future collection window" {
    var store = Store.init(std.testing.allocator, 1, 60_000, 80);
    defer store.deinit();
    const game = try store.start("group:g1", "lantern", "host", "gate");
    var clock = clock_mod.ManualClock{};
    try std.testing.expect(try store.begin(game, clock.clock()));
    var model = NarrateModel{};
    const reply = try finishNarratedRound(&store, game, clock.clock(), model.model());
    defer std.testing.allocator.free(reply);
    try std.testing.expectEqualStrings("The lantern holds.", reply);
    try std.testing.expect(game.deadline_ms > clock.clock().nowMs());
    clock.advance(1_000);
    const accepted = try store.submitAction(game, "host", "check the oil", clock.clock());
    try std.testing.expect(accepted == .accepted);
}

test "empty or failed model narration still opens a future collection window" {
    var store = Store.init(std.testing.allocator, 1, 60_000, 80);
    defer store.deinit();
    var clock = clock_mod.ManualClock{};

    const empty_game = try store.start("group:empty", "lantern", "host", "gate");
    try std.testing.expect(try store.begin(empty_game, clock.clock()));
    var empty_model = NarrateModel{ .reply = "" };
    const empty_reply = try finishNarratedRound(&store, empty_game, clock.clock(), empty_model.model());
    defer std.testing.allocator.free(empty_reply);
    try std.testing.expect(empty_reply.len > 0);
    try std.testing.expect(empty_game.deadline_ms > clock.clock().nowMs());

    const failed_game = try store.start("group:fail", "lantern", "host", "gate");
    try std.testing.expect(try store.begin(failed_game, clock.clock()));
    var failed_model = NarrateModel{ .fail = error.Unavailable };
    const failed_reply = try finishNarratedRound(&store, failed_game, clock.clock(), failed_model.model());
    defer std.testing.allocator.free(failed_reply);
    try std.testing.expect(failed_reply.len > 0);
    try std.testing.expect(failed_game.deadline_ms > clock.clock().nowMs());

    const oom_game = try store.start("group:oom", "lantern", "host", "gate");
    try std.testing.expect(try store.begin(oom_game, clock.clock()));
    var oom_model = NarrateModel{ .fail = error.OutOfMemory };
    _ = try store.submitAction(oom_game, oom_game.host_id, "open the gate", clock.clock());
    try store.resolve(oom_game, clock.clock());
    var live: @import("engine.zig").Live = .{};
    try std.testing.expectError(error.OutOfMemory, store.narrate(oom_game, live.engines(), oom_model.model()));
    try std.testing.expect(oom_game.recorded_narration.len == 0);
    try std.testing.expect(oom_game.phase == .narration);
}

test "recorded narration replay keeps the committed narration without rerolling" {
    var store = Store.init(std.testing.allocator, 1, 60_000, 80);
    defer store.deinit();
    const game = try store.start("group:g1", "lantern", "host", "gate");
    var clock = clock_mod.ManualClock{};
    try std.testing.expect(try store.begin(game, clock.clock()));
    var live: @import("engine.zig").Live = .{};
    _ = try store.submitAction(game, "host", "open the gate", clock.clock());
    try store.resolve(game, clock.clock());
    var model = NarrateModel{};
    const first = try store.narrate(game, live.engines(), model.model());
    defer std.testing.allocator.free(first);
    const roll = game.recorded_roll;
    const rng_state = game.rules.rngState();
    try std.testing.expect(game.phase == .narration);
    try std.testing.expect(game.committed);

    clock.advance(5_000);
    const replayed = try store.narrate(game, live.engines(), model.model());
    defer std.testing.allocator.free(replayed);
    try std.testing.expectEqualStrings(first, replayed);
    try std.testing.expectEqual(roll, game.recorded_roll);
    try std.testing.expectEqual(rng_state.s, game.rules.rngState().s);

    store.openLiveCollection(game, clock.clock());
    const committed_deadline = game.deadline_ms;
    const encoded = try store.encode(std.testing.allocator);
    defer std.testing.allocator.free(encoded);
    var restored = Store.init(std.testing.allocator, 99, 60_000, 80);
    defer restored.deinit();
    try restored.load(encoded);
    const loaded = restored.get(game.key).?;
    try std.testing.expectEqual(committed_deadline, loaded.deadline_ms);
    try std.testing.expect(!Store.roundDue(loaded, clock.clock()));
    clock.advance(committed_deadline - clock.clock().nowMs());
    try std.testing.expect(Store.roundDue(loaded, clock.clock()));
}

test "timeout-ended round still opens a future collection window" {
    var store = Store.init(std.testing.allocator, 1, 60_000, 80);
    defer store.deinit();
    const game = try store.start("group:g1", "lantern", "host", "gate");
    var clock = clock_mod.ManualClock{};
    try std.testing.expect(try store.begin(game, clock.clock()));
    clock.advance(60_000);
    try std.testing.expect(Store.roundDue(game, clock.clock()));
    var live: @import("engine.zig").Live = .{};
    try store.resolve(game, clock.clock());
    var model = NarrateModel{ .reply = "" };
    const reply = try store.narrate(game, live.engines(), model.model());
    defer std.testing.allocator.free(reply);
    store.openLiveCollection(game, clock.clock());
    try std.testing.expect(game.deadline_ms > clock.clock().nowMs());
    const accepted = try store.submitAction(game, "host", "check the oil", clock.clock());
    try std.testing.expect(accepted == .accepted);
}

test "join rejects a ninth player and an unusable character id" {
    var store = Store.init(std.testing.allocator, 1, 60_000, 80);
    defer store.deinit();
    const game = try store.start("group:g1", "lantern", "host", "gate");
    try std.testing.expect((try store.join(game, "")) == .invalid_id);
    var index: u8 = 1;
    while (index < trpg_core.session.max_characters) : (index += 1) {
        var buf: [8]u8 = undefined;
        const id = try std.fmt.bufPrint(&buf, "p{d}", .{index});
        try std.testing.expect((try store.join(game, id)) == .joined);
    }
    try std.testing.expectEqual(@as(usize, trpg_core.session.max_characters), game.players.items.len);
    try std.testing.expect((try store.join(game, "p-extra")) == .full);
    try std.testing.expectEqual(@as(usize, trpg_core.session.max_characters), game.players.items.len);
}

test "failed resolve leaves the collecting game unchanged" {
    var store = Store.init(std.testing.allocator, 1, 60_000, 80);
    defer store.deinit();
    const game = try store.start("group:g1", "lantern", "host", "gate");
    var clock = clock_mod.ManualClock{};
    try std.testing.expect(try store.begin(game, clock.clock()));
    _ = try store.submitAction(game, "host", "open the gate", clock.clock());
    try store.resolve(game, clock.clock());
    const committed_payload = try std.testing.allocator.dupe(u8, game.rules.last_tool_payload);
    defer std.testing.allocator.free(committed_payload);
    const committed_name = try std.testing.allocator.dupe(u8, game.rules.last_tool_name);
    defer std.testing.allocator.free(committed_name);
    store.openLiveCollection(game, clock.clock());
    _ = try store.submitAction(game, "host", "check the oil", clock.clock());
    var long_id: [65]u8 = undefined;
    @memset(&long_id, 'x');
    try game.players.append(store.allocator, .{ .id = try store.allocator.dupe(u8, &long_id) });
    const phase = game.phase;
    const rng_state = game.rules.rngState();
    try std.testing.expectError(error.InvalidCharacterId, store.resolve(game, clock.clock()));
    try std.testing.expect(game.phase == phase);
    try std.testing.expect(!game.committed);
    try std.testing.expectEqualStrings(committed_name, game.rules.last_tool_name);
    try std.testing.expectEqualStrings(committed_payload, game.rules.last_tool_payload);
    try std.testing.expectEqual(rng_state.s, game.rules.rngState().s);
    var owned_payload = false;
    for (game.rules.owned.items) |text| {
        if (std.mem.eql(u8, text, game.rules.last_tool_payload)) owned_payload = true;
    }
    try std.testing.expect(owned_payload);

    const bad = game.players.pop().?;
    store.allocator.free(bad.id);
    try store.resolve(game, clock.clock());
    try std.testing.expect(game.committed);
    try std.testing.expect(game.rules.last_tool_payload.len > 0);
}

fn expectCorruptSnapshot(bytes: []const u8) !void {
    var restored = Store.init(std.testing.allocator, 99, 60_000, 80);
    defer restored.deinit();
    try std.testing.expectError(error.CorruptGameSnapshot, restored.load(bytes));
}

fn replaceOnce(haystack: []const u8, needle: []const u8, replacement: []const u8) ![]u8 {
    const index = std.mem.indexOf(u8, haystack, needle) orelse return error.TestUnexpectedResult;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(std.testing.allocator);
    try out.appendSlice(std.testing.allocator, haystack[0..index]);
    try out.appendSlice(std.testing.allocator, replacement);
    try out.appendSlice(std.testing.allocator, haystack[index + needle.len ..]);
    return out.toOwnedSlice(std.testing.allocator);
}

test "malformed game snapshot input is rejected" {
    var store = Store.init(std.testing.allocator, 1, 60_000, 80);
    defer store.deinit();
    const game = try store.start("group:g1", "lantern", "host", "gate");
    var clock = clock_mod.ManualClock{};
    try std.testing.expect(try store.begin(game, clock.clock()));
    const encoded = try store.encode(std.testing.allocator);
    defer std.testing.allocator.free(encoded);

    try expectCorruptSnapshot("G game-1\thost\n");
    try expectCorruptSnapshot("P 1 1\nZ leftover\n");
    try expectCorruptSnapshot("Y missing-game\thost\t0\n");
    try expectCorruptSnapshot("A missing-game\thost\tlook\n");
    try expectCorruptSnapshot("Y game-1\thost\n");
    try expectCorruptSnapshot("P nope 1\n");
    try expectCorruptSnapshot("R missing-game\tlobby 1 2 3 4\t\t\t\t\n");
    try expectCorruptSnapshot("R game-1\tlobby nope 2 3 4\t\t\t\t\n");
    try expectCorruptSnapshot("R game-1\tlobby 1 2 3 4\t\t\t\tnope\n");
    const duplicate_player = try std.fmt.allocPrint(std.testing.allocator, "{s}Y {s}\thost\t0\n", .{ encoded, game.key });
    defer std.testing.allocator.free(duplicate_player);
    try expectCorruptSnapshot(duplicate_player);
    const duplicate_departed = try std.fmt.allocPrint(std.testing.allocator, "{s}Y {s}\thost\t1\n", .{ encoded, game.key });
    defer std.testing.allocator.free(duplicate_departed);
    try expectCorruptSnapshot(duplicate_departed);
    const unknown_action = try std.fmt.allocPrint(std.testing.allocator, "{s}A {s}\tghost\tlook\n", .{ encoded, game.key });
    defer std.testing.allocator.free(unknown_action);
    try expectCorruptSnapshot(unknown_action);
    _ = try store.submitAction(game, "host", "open the gate", clock.clock());
    const with_action = try store.encode(std.testing.allocator);
    defer std.testing.allocator.free(with_action);
    const duplicate_action = try std.fmt.allocPrint(std.testing.allocator, "{s}A {s}\thost\tagain\n", .{ with_action, game.key });
    defer std.testing.allocator.free(duplicate_action);
    try expectCorruptSnapshot(duplicate_action);

    const bad_deadline = try replaceOnce(encoded, "action_collection 0 60000 ", "action_collection 0 nope ");
    defer std.testing.allocator.free(bad_deadline);
    try expectCorruptSnapshot(bad_deadline);

    var restored = Store.init(std.testing.allocator, 99, 60_000, 80);
    defer restored.deinit();
    try restored.load(encoded);
    try std.testing.expectEqual(@as(i64, 60_000), restored.get(game.key).?.deadline_ms);
}

test "getByChannel ignores an active game from another channel" {
    var store = Store.init(std.testing.allocator, 1, 60_000, 80);
    defer store.deinit();
    const local = try store.start("group:g-local", "lantern-watch", "host", "gate");
    const foreign = try store.start("group:g-other", "lantern-watch", "host", "gate");
    const found = store.getByChannel("group:g-local", foreign.key).?;
    try std.testing.expectEqualStrings(local.key, found.key);
}
