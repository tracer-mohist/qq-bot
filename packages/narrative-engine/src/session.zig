//! Modular narrative aggregate and session cursor.
//!
//! Narrative state (scene, world, queue, round) is independent of conversation
//! history. `BranchCursor` is a linear seam: a later interaction-tree model can
//! replace cursor walking without changing the reducer or world codec.

const std = @import("std");
const dice = @import("world.zig");
const scene = @import("scene.zig");
const world_mod = @import("world.zig");

pub const GraphDef = scene.GraphDef;
pub const ClockDef = world_mod.ClockDef;
pub const World = world_mod.World;
pub const Audience = world_mod.Audience;

pub const Phase = enum {
    lobby,
    character_creation,
    prologue,
    action_collection,
    resolution,
    narration,
    ending,
};

pub const max_action_len: usize = 80;
pub const collection_timeout_ms: i64 = 60_000;
pub const max_model_calls_per_round: u8 = 2;
pub const max_proposals: usize = 12;
pub const max_rolls: usize = 8;

pub const Clock = struct {
    now_ms: i64,
};

pub const Rng = struct {
    ptr: *anyopaque,
    next_u64: *const fn (*anyopaque) u64,

    pub fn next(self: Rng) u64 {
        return self.next_u64(self.ptr);
    }
};

pub const BranchCursor = struct {
    id: u64 = 1,
    parent_id: ?u64 = null,
    leaf_id: u64 = 1,

    pub fn advanceLinear(self: *BranchCursor) void {
        self.parent_id = self.leaf_id;
        self.leaf_id += 1;
        self.id = self.leaf_id;
    }
};

pub const OwnedBeat = struct {
    id: []u8,
    prompt: []u8,
};

pub const OwnedTransition = struct {
    to: []u8,
    label: []u8,
    require_flag: ?[]u8,
    require_fact_key: ?[]u8,
    require_fact_value: ?[]u8,
};

pub const OwnedScene = struct {
    id: []u8,
    title: []u8,
    summary: []u8,
    beats: []OwnedBeat,
    transitions: []OwnedTransition,
    npcs: [][]u8,
};

pub const CollectedAction = struct {
    actor: []u8,
    text: []u8,
};

pub const PathEntry = struct {
    visibility: world_mod.PathVisibility,
    owner: ?[]u8,
    text: []u8,
};

pub const max_path_entries: usize = 64;
pub const max_path_text: usize = 240;

pub const Proposal = struct {
    actor: []u8,
    intent: []u8,
    target: []u8,
    check: []u8,
};

pub const CommittedRoll = struct {
    actor: []u8,
    expr: dice.Expr,
    total: i32,
    success: ?bool,
};

/// Narrative commit payload. HP, items, and roll totals stay in trpg-core.
pub const Resolution = struct {
    flags: []const FlagIn = &.{},
    facts: []const FactIn = &.{},
    scene: ?[]const u8 = null,
};

pub const FlagIn = struct {
    id: []const u8,
    value: bool,
    visibility: world_mod.Visibility = .public,
    owner: ?[]const u8 = null,
};

pub const FactIn = struct {
    key: []const u8,
    value: []const u8,
    visibility: world_mod.Visibility = .public,
    owner: ?[]const u8 = null,
};

pub const ModelKind = enum { interpret, narrate, npc };

pub const Command = union(enum) {
    begin_collection,
    submit_action: struct { actor: []const u8, text: []const u8 },
    close_collection,
    timer_fired: struct { timer_id: u32, generation: u32 },
    model_result: struct { kind: ModelKind, text: []const u8 },
    model_failed: ModelKind,
    commit_resolution: Resolution,
    persist_marked,
    finish_narration,
    end_game,
};

pub const Event = union(enum) {
    collection_opened: struct { now_ms: i64, timer_id: u32, generation: u32, fire_at_ms: i64 },
    action_accepted: struct { actor: []const u8, text: []const u8, now_ms: i64 },
    command_rejected: struct { reason: []const u8, now_ms: i64 },
    collection_closed: struct { now_ms: i64, timer_id: u32, generation: u32 },
    model_intent: struct { kind: ModelKind, now_ms: i64 },
    model_recorded: struct { kind: ModelKind, text: []const u8, fallback: bool, now_ms: i64 },
    proposals_recorded,
    round_committed: struct { now_ms: i64 },
    persist_recorded: struct { now_ms: i64 },
    narration_recorded,
    fallback_used: ModelKind,
    narration_advanced,
    game_ended,
};

pub const TimerArm = struct {
    timer_id: u32,
    generation: u32,
    fire_at_ms: i64,
    kind: enum { turn_timeout, model_deadline },
};

pub const OutboxItem = struct {
    audience: Audience,
    text: []const u8,
};

pub const ModelRequest = struct {
    kind: ModelKind,
    context: []const u8,
};

pub const Effect = union(enum) {
    arm_timer: TimerArm,
    cancel_timer: struct { timer_id: u32, generation: u32 },
    enqueue_outbox: OutboxItem,
    request_model: ModelRequest,
};

pub const InitOptions = struct {
    graph: GraphDef,
    channel: Channel,
    players: []const PlayerDef,
    clocks: []const ClockDef = &.{},
    seed: u64 = 1,
    table_id: []const u8 = "",
};

pub const SessionError = error{
    EmptyGraph,
    TooManyScenes,
    DuplicateScene,
    UnknownStart,
    UnknownTarget,
    InvalidId,
    TooManyBeats,
    TooManyTransitions,
    DuplicateBeat,
    InvalidClock,
    TooManyClocks,
    DuplicateClock,
    UnknownClock,
    TooManyFlags,
    TooManyFacts,
    TooManyStats,
    TextTooLong,
    MissingOwner,
    InvalidName,
    EmptyQueue,
    TooManyPlayers,
    DuplicatePlayer,
    UnknownPlayer,
    ChannelMismatch,
    WrongPhase,
    SessionEnded,
    TransitionBlocked,
    UnknownScene,
    TooManyRolls,
    InvalidExpr,
    CountOutOfRange,
    SidesOutOfRange,
    ModifierOutOfRange,
    Empty,
    ActionRejected,
    NotCommitted,
    NotPersisted,
    ModelBudget,
    InvalidModelOutput,
    WriteFailed,
    OutOfMemory,
};

pub const ApplyOutcome = struct {
    events: std.ArrayList(Event) = .empty,
    effects: std.ArrayList(Effect) = .empty,
    owned_text: std.ArrayList([]u8) = .empty,

    pub fn deinit(self: *ApplyOutcome, gpa: std.mem.Allocator) void {
        for (self.owned_text.items) |text| gpa.free(text);
        self.owned_text.deinit(gpa);
        self.events.deinit(gpa);
        self.effects.deinit(gpa);
        self.* = .{};
    }
};

pub const Decision = ApplyOutcome;

pub const NarrativeState = struct {
    scenes: []OwnedScene,
    scene_index: usize,
    beat_index: u32 = 0,
    turn: u32 = 1,
    phase: Phase = .lobby,
    queue: TurnQueue,
    world: World = .{},
    actions: std.ArrayList(CollectedAction) = .empty,
    proposals: std.ArrayList(Proposal) = .empty,
    rolls: std.ArrayList(CommittedRoll) = .empty,
    narration: std.ArrayList(u8) = .empty,
    path: std.ArrayList(PathEntry) = .empty,
    committed: bool = false,
    persisted: bool = false,
    model_calls: u8 = 0,
    timer_id: u32 = 1,
    timer_generation: u32 = 1,
    collection_open: bool = false,
};

pub const Session = struct {
    gpa: std.mem.Allocator,
    seed: u64,
    channel: Channel,
    table_id: []u8,
    narrative: NarrativeState,
    branch: BranchCursor = .{},

    pub fn init(gpa: std.mem.Allocator, options: InitOptions) SessionError!Session {
        try scene.validateGraph(options.graph);
        if (options.table_id.len > 0 and !scene.validId(options.table_id)) return error.InvalidId;
        const table_id = try gpa.dupe(u8, options.table_id);
        const scenes = copyScenes(gpa, options.graph.scenes) catch |err| {
            gpa.free(table_id);
            return err;
        };
        const queue = initQueue(gpa, options.channel, options.players) catch |err| {
            freeScenes(gpa, scenes);
            gpa.free(table_id);
            return err;
        };
        var session: Session = .{
            .gpa = gpa,
            .seed = options.seed,
            .channel = options.channel,
            .table_id = table_id,
            .narrative = .{
                .scenes = scenes,
                .scene_index = scene.findScene(options.graph.scenes, options.graph.start).?,
                .queue = queue,
                .phase = .lobby,
            },
        };
        errdefer session.deinit();
        for (options.clocks) |clock| try session.narrative.world.addClock(gpa, clock);
        return session;
    }

    pub fn deinit(self: *Session) void {
        self.gpa.free(self.table_id);
        freeScenes(self.gpa, self.narrative.scenes);
        self.narrative.queue.deinit(self.gpa);
        self.narrative.world.deinit(self.gpa);
        self.clearActions();
        self.narrative.actions.deinit(self.gpa);
        self.clearProposals();
        self.narrative.proposals.deinit(self.gpa);
        self.clearRolls();
        self.narrative.rolls.deinit(self.gpa);
        self.narrative.narration.deinit(self.gpa);
        self.clearPath();
        self.narrative.path.deinit(self.gpa);
        self.* = undefined;
    }

    pub fn currentScene(self: *const Session) *const OwnedScene {
        return &self.narrative.scenes[self.narrative.scene_index];
    }

    pub fn currentBeat(self: *const Session) ?*const OwnedBeat {
        const beats = self.currentScene().beats;
        if (beats.len == 0) return null;
        const index = @min(self.narrative.beat_index, beats.len - 1);
        return &beats[index];
    }

    pub fn currentActor(self: *const Session) ?*const Player {
        return self.narrative.queue.current();
    }

    pub fn phase(self: *const Session) Phase {
        return self.narrative.phase;
    }

    pub fn findSceneIndex(self: *const Session, id: []const u8) ?usize {
        for (self.narrative.scenes, 0..) |item, i| {
            if (std.mem.eql(u8, item.id, id)) return i;
        }
        return null;
    }

    pub fn transitionAllowed(self: *const Session, to: []const u8) bool {
        if (std.mem.eql(u8, self.currentScene().id, to)) return true;
        for (self.currentScene().transitions) |transition| {
            if (!std.mem.eql(u8, transition.to, to)) continue;
            if (transition.require_flag) |flag| {
                if (!self.narrative.world.flagValue(flag)) return false;
            }
            if (transition.require_fact_key) |key| {
                const expected = transition.require_fact_value orelse "";
                const actual = self.narrative.world.factValue(key) orelse return false;
                if (!std.mem.eql(u8, actual, expected)) return false;
            }
            return true;
        }
        return false;
    }

    pub fn apply(self: *Session, command: Command, clock: Clock, rng: Rng) SessionError!ApplyOutcome {
        _ = rng;
        var outcome: ApplyOutcome = .{};
        errdefer outcome.deinit(self.gpa);
        switch (command) {
            .begin_collection => try self.beginCollection(clock, &outcome),
            .submit_action => |payload| try self.submitAction(payload.actor, payload.text, &outcome),
            .close_collection => try self.closeCollection(&outcome),
            .timer_fired => |payload| try self.onTimer(payload.timer_id, payload.generation, &outcome),
            .model_result => |payload| try self.onModelResult(payload.kind, payload.text, &outcome),
            .model_failed => |kind| try self.onModelFailed(kind, &outcome),
            .commit_resolution => |resolution| try self.commitResolution(resolution, &outcome),
            .persist_marked => try self.markPersisted(&outcome),
            .finish_narration => try self.finishNarration(&outcome),
            .end_game => try self.endGame(&outcome),
        }
        return outcome;
    }

    /// Pure decision: validate the command against current state and name the
    /// events/effects that would be recorded. Does not mutate `self`.
    pub fn decide(self: *const Session, command: Command, clock: Clock) SessionError!Decision {
        var decision: Decision = .{};
        errdefer decision.deinit(self.gpa);
        switch (command) {
            .begin_collection => {
                if (self.narrative.phase == .ending) return error.SessionEnded;
                if (self.narrative.collection_open) return error.WrongPhase;
                const generation = self.narrative.timer_generation + 1;
                const fire_at_ms = clock.now_ms + collection_timeout_ms;
                try decision.events.append(self.gpa, .{ .collection_opened = .{
                    .now_ms = clock.now_ms,
                    .timer_id = self.narrative.timer_id,
                    .generation = generation,
                    .fire_at_ms = fire_at_ms,
                } });
                try decision.effects.append(self.gpa, .{ .arm_timer = .{
                    .timer_id = self.narrative.timer_id,
                    .generation = generation,
                    .fire_at_ms = fire_at_ms,
                    .kind = .turn_timeout,
                } });
            },
            .submit_action => |payload| {
                if (!self.narrative.collection_open or self.narrative.phase != .action_collection) {
                    try decision.events.append(self.gpa, .{ .command_rejected = .{ .reason = "collection_closed", .now_ms = clock.now_ms } });
                } else if (!self.narrative.queue.contains(payload.actor)) {
                    return error.UnknownPlayer;
                } else if (payload.text.len == 0 or payload.text.len > max_action_len) {
                    return error.TextTooLong;
                } else if (!safePlayerText(payload.text)) {
                    return error.ActionRejected;
                } else {
                    var duplicate = false;
                    for (self.narrative.actions.items) |existing| {
                        if (std.mem.eql(u8, existing.actor, payload.actor)) duplicate = true;
                    }
                    if (duplicate) {
                        try decision.events.append(self.gpa, .{ .command_rejected = .{ .reason = "duplicate_action", .now_ms = clock.now_ms } });
                    } else {
                        try decision.events.append(self.gpa, .{ .action_accepted = .{
                            .actor = payload.actor,
                            .text = payload.text,
                            .now_ms = clock.now_ms,
                        } });
                    }
                }
            },
            .close_collection => {
                if (!self.narrative.collection_open) {
                    try decision.events.append(self.gpa, .{ .command_rejected = .{ .reason = "collection_closed", .now_ms = clock.now_ms } });
                } else {
                    try decision.events.append(self.gpa, .{ .collection_closed = .{
                        .now_ms = clock.now_ms,
                        .timer_id = self.narrative.timer_id,
                        .generation = self.narrative.timer_generation,
                    } });
                    try decision.events.append(self.gpa, .{ .model_intent = .{ .kind = .interpret, .now_ms = clock.now_ms } });
                    try decision.effects.append(self.gpa, .{ .cancel_timer = .{
                        .timer_id = self.narrative.timer_id,
                        .generation = self.narrative.timer_generation,
                    } });
                }
            },
            .timer_fired => |payload| {
                if (payload.timer_id != self.narrative.timer_id or payload.generation != self.narrative.timer_generation or !self.narrative.collection_open) {
                    try decision.events.append(self.gpa, .{ .command_rejected = .{ .reason = "stale_timer", .now_ms = clock.now_ms } });
                } else {
                    try decision.events.append(self.gpa, .{ .collection_closed = .{
                        .now_ms = clock.now_ms,
                        .timer_id = payload.timer_id,
                        .generation = payload.generation,
                    } });
                    try decision.events.append(self.gpa, .{ .model_intent = .{ .kind = .interpret, .now_ms = clock.now_ms } });
                }
            },
            .model_result => |payload| {
                const recorded = try self.gpa.dupe(u8, payload.text);
                try decision.owned_text.append(self.gpa, recorded);
                try decision.events.append(self.gpa, .{ .model_recorded = .{
                    .kind = payload.kind,
                    .text = recorded,
                    .fallback = false,
                    .now_ms = clock.now_ms,
                } });
            },
            .model_failed => |kind| {
                const recorded = try self.gpa.dupe(u8, "fallback");
                try decision.owned_text.append(self.gpa, recorded);
                try decision.events.append(self.gpa, .{ .model_recorded = .{
                    .kind = kind,
                    .text = recorded,
                    .fallback = true,
                    .now_ms = clock.now_ms,
                } });
            },
            .commit_resolution => {
                if (self.narrative.phase != .resolution or self.narrative.committed) return error.WrongPhase;
                try decision.events.append(self.gpa, .{ .round_committed = .{ .now_ms = clock.now_ms } });
            },
            .persist_marked => {
                if (!self.narrative.committed) return error.NotCommitted;
                try decision.events.append(self.gpa, .{ .persist_recorded = .{ .now_ms = clock.now_ms } });
                try decision.events.append(self.gpa, .{ .model_intent = .{ .kind = .narrate, .now_ms = clock.now_ms } });
            },
            .finish_narration => {
                if (self.narrative.phase != .narration) return error.WrongPhase;
                if (!self.narrative.persisted) return error.NotPersisted;
                try decision.events.append(self.gpa, .narration_advanced);
            },
            .end_game => try decision.events.append(self.gpa, .game_ended),
        }
        return decision;
    }

    /// Pure event reducer. Replay feeds recorded events here and never re-calls the model.
    pub fn applyEvent(self: *Session, event: Event) SessionError!void {
        switch (event) {
            .collection_opened => |payload| {
                self.clearActions();
                self.clearProposals();
                self.clearRolls();
                self.narrative.narration.clearRetainingCapacity();
                self.narrative.committed = false;
                self.narrative.persisted = false;
                self.narrative.model_calls = 0;
                self.narrative.phase = .action_collection;
                self.narrative.collection_open = true;
                self.narrative.timer_id = payload.timer_id;
                self.narrative.timer_generation = payload.generation;
            },
            .action_accepted => |payload| {
                const owned_actor = try self.gpa.dupe(u8, payload.actor);
                errdefer self.gpa.free(owned_actor);
                const owned_text = try self.gpa.dupe(u8, payload.text);
                errdefer self.gpa.free(owned_text);
                try self.narrative.actions.append(self.gpa, .{ .actor = owned_actor, .text = owned_text });
                try self.appendPath(.player, payload.actor, payload.text);
            },
            .command_rejected => {},
            .collection_closed => {
                self.narrative.collection_open = false;
            },
            .model_intent => |payload| {
                self.narrative.model_calls += 1;
                if (payload.kind == .interpret) self.narrative.phase = .resolution;
                if (payload.kind == .narrate or payload.kind == .npc) self.narrative.phase = .narration;
            },
            .model_recorded => |payload| try self.applyRecordedModel(payload.kind, payload.text, payload.fallback),
            .proposals_recorded, .narration_recorded, .fallback_used => {},
            .round_committed => {
                self.narrative.committed = true;
            },
            .persist_recorded => {
                self.narrative.persisted = true;
            },
            .narration_advanced => {
                self.narrative.turn += 1;
                self.narrative.queue.round += 1;
                self.branch.advanceLinear();
                self.narrative.phase = .prologue;
            },
            .game_ended => self.narrative.phase = .ending,
        }
    }

    pub fn replay(self: *Session, events: []const Event) SessionError!void {
        for (events) |event| try self.applyEvent(event);
    }

    fn applyRecordedModel(self: *Session, kind: ModelKind, text: []const u8, fallback: bool) SessionError!void {
        const action = @import("action.zig");
        const prompt = @import("prompt.zig");
        switch (kind) {
            .interpret => {
                if (fallback) {
                    var outcome: ApplyOutcome = .{};
                    defer outcome.deinit(self.gpa);
                    try self.fallbackInterpret(&outcome);
                    return;
                }
                action.parseInterpret(self, text) catch {
                    var outcome: ApplyOutcome = .{};
                    defer outcome.deinit(self.gpa);
                    try self.fallbackInterpret(&outcome);
                };
            },
            .narrate, .npc => {
                const narration = if (fallback)
                    try prompt.fallbackNarration(self, self.gpa)
                else
                    action.parseNarration(self.gpa, text) catch try prompt.fallbackNarration(self, self.gpa);
                defer self.gpa.free(narration);
                self.narrative.narration.clearRetainingCapacity();
                try self.narrative.narration.appendSlice(self.gpa, narration);
                try self.appendPath(.public, null, narration);
            },
        }
    }

    fn beginCollection(self: *Session, clock: Clock, outcome: *ApplyOutcome) SessionError!void {
        if (self.narrative.phase == .ending) return error.SessionEnded;
        if (self.narrative.collection_open) return error.WrongPhase;
        self.clearActions();
        self.clearProposals();
        self.clearRolls();
        self.narrative.narration.clearRetainingCapacity();
        self.narrative.committed = false;
        self.narrative.persisted = false;
        self.narrative.model_calls = 0;
        self.narrative.phase = .action_collection;
        self.narrative.collection_open = true;
        self.narrative.timer_generation += 1;
        const fire_at_ms = clock.now_ms + collection_timeout_ms;
        try outcome.events.append(self.gpa, .{ .collection_opened = .{
            .now_ms = clock.now_ms,
            .timer_id = self.narrative.timer_id,
            .generation = self.narrative.timer_generation,
            .fire_at_ms = fire_at_ms,
        } });
        try outcome.effects.append(self.gpa, .{ .arm_timer = .{
            .timer_id = self.narrative.timer_id,
            .generation = self.narrative.timer_generation,
            .fire_at_ms = fire_at_ms,
            .kind = .turn_timeout,
        } });
    }

    fn submitAction(self: *Session, actor: []const u8, text: []const u8, outcome: *ApplyOutcome) SessionError!void {
        if (!self.narrative.collection_open or self.narrative.phase != .action_collection) {
            try outcome.events.append(self.gpa, .{ .command_rejected = .{ .reason = "collection_closed", .now_ms = 0 } });
            return;
        }
        if (!self.narrative.queue.contains(actor)) return error.UnknownPlayer;
        if (text.len == 0 or text.len > max_action_len) return error.TextTooLong;
        if (!safePlayerText(text)) return error.ActionRejected;
        for (self.narrative.actions.items) |existing| {
            if (std.mem.eql(u8, existing.actor, actor)) {
                try outcome.events.append(self.gpa, .{ .command_rejected = .{ .reason = "duplicate_action", .now_ms = 0 } });
                return;
            }
        }
        const owned_actor = try self.gpa.dupe(u8, actor);
        errdefer self.gpa.free(owned_actor);
        const owned_text = try self.gpa.dupe(u8, text);
        errdefer self.gpa.free(owned_text);
        try self.narrative.actions.append(self.gpa, .{ .actor = owned_actor, .text = owned_text });
        try self.appendPath(.player, actor, text);
        try outcome.events.append(self.gpa, .{ .action_accepted = .{ .actor = owned_actor, .text = owned_text, .now_ms = 0 } });
        if (self.narrative.actions.items.len == self.narrative.queue.players.items.len) {
            try self.closeCollection(outcome);
        }
    }

    fn closeCollection(self: *Session, outcome: *ApplyOutcome) SessionError!void {
        if (!self.narrative.collection_open) {
            try outcome.events.append(self.gpa, .{ .command_rejected = .{ .reason = "collection_closed", .now_ms = 0 } });
            return;
        }
        self.narrative.collection_open = false;
        try outcome.effects.append(self.gpa, .{ .cancel_timer = .{
            .timer_id = self.narrative.timer_id,
            .generation = self.narrative.timer_generation,
        } });
        try outcome.events.append(self.gpa, .{ .collection_closed = .{
            .now_ms = 0,
            .timer_id = self.narrative.timer_id,
            .generation = self.narrative.timer_generation,
        } });
        try self.requestModel(.interpret, outcome);
    }

    fn onTimer(self: *Session, timer_id: u32, generation: u32, outcome: *ApplyOutcome) SessionError!void {
        if (timer_id != self.narrative.timer_id or generation != self.narrative.timer_generation) {
            try outcome.events.append(self.gpa, .{ .command_rejected = .{ .reason = "stale_timer", .now_ms = 0 } });
            return;
        }
        if (self.narrative.collection_open) {
            try self.closeCollection(outcome);
            return;
        }
        try outcome.events.append(self.gpa, .{ .command_rejected = .{ .reason = "stale_timer", .now_ms = 0 } });
    }

    fn requestModel(self: *Session, kind: ModelKind, outcome: *ApplyOutcome) SessionError!void {
        if (self.narrative.model_calls >= max_model_calls_per_round) return error.ModelBudget;
        const prompt = @import("prompt.zig");
        const context = try prompt.allocFor(self, kind, self.gpa);
        try outcome.owned_text.append(self.gpa, context);
        self.narrative.model_calls += 1;
        if (kind == .interpret) self.narrative.phase = .resolution;
        if (kind == .narrate) self.narrative.phase = .narration;
        try outcome.events.append(self.gpa, .{ .model_intent = .{ .kind = kind, .now_ms = 0 } });
        try outcome.effects.append(self.gpa, .{ .request_model = .{ .kind = kind, .context = context } });
    }

    fn onModelResult(self: *Session, kind: ModelKind, text: []const u8, outcome: *ApplyOutcome) SessionError!void {
        const action = @import("action.zig");
        switch (kind) {
            .interpret => {
                action.parseInterpret(self, text) catch {
                    try self.fallbackInterpret(outcome);
                    return;
                };
                const recorded = try self.gpa.dupe(u8, text);
                try outcome.owned_text.append(self.gpa, recorded);
                try outcome.events.append(self.gpa, .{ .model_recorded = .{
                    .kind = .interpret,
                    .text = recorded,
                    .fallback = false,
                    .now_ms = 0,
                } });
                try outcome.events.append(self.gpa, .proposals_recorded);
            },
            .narrate, .npc => {
                const narration = action.parseNarration(self.gpa, text) catch {
                    try self.useFallbackNarration(kind, outcome);
                    return;
                };
                defer self.gpa.free(narration);
                self.narrative.narration.clearRetainingCapacity();
                try self.narrative.narration.appendSlice(self.gpa, narration);
                try self.appendPath(.public, null, narration);
                const recorded = try self.gpa.dupe(u8, text);
                try outcome.owned_text.append(self.gpa, recorded);
                try outcome.events.append(self.gpa, .{ .model_recorded = .{
                    .kind = kind,
                    .text = recorded,
                    .fallback = false,
                    .now_ms = 0,
                } });
                try outcome.events.append(self.gpa, .narration_recorded);
                const public_text = try self.gpa.dupe(u8, self.narrative.narration.items);
                try outcome.owned_text.append(self.gpa, public_text);
                try outcome.effects.append(self.gpa, .{ .enqueue_outbox = .{
                    .audience = if (self.channel == .group) .group else .{ .player = self.narrative.queue.players.items[0].id },
                    .text = public_text,
                } });
            },
        }
    }

    fn onModelFailed(self: *Session, kind: ModelKind, outcome: *ApplyOutcome) SessionError!void {
        switch (kind) {
            .interpret => try self.fallbackInterpret(outcome),
            .narrate, .npc => try self.useFallbackNarration(kind, outcome),
        }
    }

    fn fallbackInterpret(self: *Session, outcome: *ApplyOutcome) SessionError!void {
        self.clearProposals();
        for (self.narrative.actions.items) |action_item| {
            try self.narrative.proposals.append(self.gpa, .{
                .actor = try self.gpa.dupe(u8, action_item.actor),
                .intent = try self.gpa.dupe(u8, "act"),
                .target = try self.gpa.dupe(u8, ""),
                .check = try self.gpa.dupe(u8, ""),
            });
        }
        const recorded = try self.gpa.dupe(u8, "fallback-interpret");
        try outcome.owned_text.append(self.gpa, recorded);
        try outcome.events.append(self.gpa, .{ .model_recorded = .{
            .kind = .interpret,
            .text = recorded,
            .fallback = true,
            .now_ms = 0,
        } });
        try outcome.events.append(self.gpa, .{ .fallback_used = .interpret });
        try outcome.events.append(self.gpa, .proposals_recorded);
    }

    fn commitResolution(self: *Session, resolution: Resolution, outcome: *ApplyOutcome) SessionError!void {
        if (self.narrative.phase != .resolution) return error.WrongPhase;
        if (self.narrative.committed) return error.WrongPhase;
        for (resolution.flags) |flag| {
            try self.narrative.world.setFlagVis(self.gpa, flag.id, flag.value, flag.visibility, flag.owner);
        }
        for (resolution.facts) |fact| {
            try self.narrative.world.setFactVis(self.gpa, fact.key, fact.value, fact.visibility, fact.owner);
        }
        if (resolution.scene) |dest| {
            const index = self.findSceneIndex(dest) orelse return error.UnknownScene;
            if (!self.transitionAllowed(dest)) return error.TransitionBlocked;
            if (index != self.narrative.scene_index) {
                self.narrative.scene_index = index;
                self.narrative.beat_index = 0;
            }
        } else {
            self.advanceBeat();
        }
        self.narrative.committed = true;
        try outcome.events.append(self.gpa, .{ .round_committed = .{ .now_ms = 0 } });
    }

    fn markPersisted(self: *Session, outcome: *ApplyOutcome) SessionError!void {
        if (!self.narrative.committed) return error.NotCommitted;
        self.narrative.persisted = true;
        try outcome.events.append(self.gpa, .{ .persist_recorded = .{ .now_ms = 0 } });
        try self.requestModel(.narrate, outcome);
    }

    fn useFallbackNarration(self: *Session, kind: ModelKind, outcome: *ApplyOutcome) SessionError!void {
        const prompt = @import("prompt.zig");
        const text = try prompt.fallbackNarration(self, self.gpa);
        self.narrative.narration.clearRetainingCapacity();
        try self.narrative.narration.appendSlice(self.gpa, text);
        try self.appendPath(.public, null, text);
        try outcome.owned_text.append(self.gpa, text);
        const recorded = try self.gpa.dupe(u8, text);
        try outcome.owned_text.append(self.gpa, recorded);
        try outcome.events.append(self.gpa, .{ .model_recorded = .{
            .kind = kind,
            .text = recorded,
            .fallback = true,
            .now_ms = 0,
        } });
        try outcome.events.append(self.gpa, .{ .fallback_used = kind });
        try outcome.events.append(self.gpa, .narration_recorded);
        try outcome.effects.append(self.gpa, .{ .enqueue_outbox = .{
            .audience = if (self.channel == .group) .group else .{ .player = self.narrative.queue.players.items[0].id },
            .text = text,
        } });
    }

    fn finishNarration(self: *Session, outcome: *ApplyOutcome) SessionError!void {
        if (self.narrative.phase != .narration) return error.WrongPhase;
        if (!self.narrative.persisted) return error.NotPersisted;
        self.narrative.turn += 1;
        self.narrative.queue.round += 1;
        self.branch.advanceLinear();
        self.narrative.phase = .prologue;
        try outcome.events.append(self.gpa, .narration_advanced);
    }

    fn endGame(self: *Session, outcome: *ApplyOutcome) SessionError!void {
        self.narrative.phase = .ending;
        try outcome.events.append(self.gpa, .game_ended);
    }

    fn advanceBeat(self: *Session) void {
        const beats = self.currentScene().beats;
        if (beats.len == 0) return;
        if (self.narrative.beat_index + 1 < beats.len) self.narrative.beat_index += 1;
    }

    fn clearActions(self: *Session) void {
        for (self.narrative.actions.items) |item| {
            self.gpa.free(item.actor);
            self.gpa.free(item.text);
        }
        self.narrative.actions.clearRetainingCapacity();
    }

    pub fn clearProposals(self: *Session) void {
        for (self.narrative.proposals.items) |item| {
            self.gpa.free(item.actor);
            self.gpa.free(item.intent);
            self.gpa.free(item.target);
            self.gpa.free(item.check);
        }
        self.narrative.proposals.clearRetainingCapacity();
    }

    fn clearRolls(self: *Session) void {
        for (self.narrative.rolls.items) |item| self.gpa.free(item.actor);
        self.narrative.rolls.clearRetainingCapacity();
    }

    fn clearPath(self: *Session) void {
        for (self.narrative.path.items) |entry| {
            self.gpa.free(entry.text);
            if (entry.owner) |owner| self.gpa.free(owner);
        }
        self.narrative.path.clearRetainingCapacity();
    }

    pub fn appendPath(
        self: *Session,
        visibility: world_mod.PathVisibility,
        owner: ?[]const u8,
        text: []const u8,
    ) SessionError!void {
        if (text.len == 0 or text.len > max_path_text) return error.TextTooLong;
        if (self.narrative.path.items.len >= max_path_entries) {
            const dropped = self.narrative.path.orderedRemove(0);
            self.gpa.free(dropped.text);
            if (dropped.owner) |who| self.gpa.free(who);
        }
        const owned_text = try self.gpa.dupe(u8, text);
        errdefer self.gpa.free(owned_text);
        const owned_owner = if (owner) |who| try self.gpa.dupe(u8, who) else null;
        errdefer if (owned_owner) |who| self.gpa.free(who);
        try self.narrative.path.append(self.gpa, .{
            .visibility = visibility,
            .owner = owned_owner,
            .text = owned_text,
        });
    }

    /// Linear v1 active path. A later history tree feeds the same slice shape.
    pub fn activePath(self: *const Session) []const PathEntry {
        return self.narrative.path.items;
    }
};

pub fn safePlayerText(text: []const u8) bool {
    for (text) |c| {
        if (c < 0x20 or c == '{' or c == '}' or c == '`') return false;
    }
    return true;
}

fn copyScenes(gpa: std.mem.Allocator, defs: []const scene.SceneDef) SessionError![]OwnedScene {
    const scenes = try gpa.alloc(OwnedScene, defs.len);
    errdefer gpa.free(scenes);
    var filled: usize = 0;
    errdefer {
        var i: usize = 0;
        while (i < filled) : (i += 1) freeScene(gpa, scenes[i]);
    }
    for (defs, 0..) |def, i| {
        scenes[i] = try copyScene(gpa, def);
        filled = i + 1;
    }
    return scenes;
}

fn copyScene(gpa: std.mem.Allocator, def: scene.SceneDef) SessionError!OwnedScene {
    const beats = try gpa.alloc(OwnedBeat, def.beats.len);
    errdefer gpa.free(beats);
    var beat_filled: usize = 0;
    errdefer {
        var i: usize = 0;
        while (i < beat_filled) : (i += 1) {
            gpa.free(beats[i].id);
            gpa.free(beats[i].prompt);
        }
    }
    for (def.beats, 0..) |beat, i| {
        const id = try gpa.dupe(u8, beat.id);
        errdefer gpa.free(id);
        beats[i] = .{ .id = id, .prompt = try gpa.dupe(u8, beat.prompt) };
        beat_filled = i + 1;
    }

    const transitions = try gpa.alloc(OwnedTransition, def.transitions.len);
    errdefer gpa.free(transitions);
    var tr_filled: usize = 0;
    errdefer {
        var i: usize = 0;
        while (i < tr_filled) : (i += 1) freeTransition(gpa, transitions[i]);
    }
    for (def.transitions, 0..) |transition, i| {
        transitions[i] = .{
            .to = try gpa.dupe(u8, transition.to),
            .label = try gpa.dupe(u8, transition.label),
            .require_flag = if (transition.require_flag) |flag| try gpa.dupe(u8, flag) else null,
            .require_fact_key = if (transition.require_fact_key) |key| try gpa.dupe(u8, key) else null,
            .require_fact_value = if (transition.require_fact_value) |value| try gpa.dupe(u8, value) else null,
        };
        tr_filled = i + 1;
    }

    const npcs = try gpa.alloc([]u8, def.npcs.len);
    errdefer gpa.free(npcs);
    var npc_filled: usize = 0;
    errdefer {
        var i: usize = 0;
        while (i < npc_filled) : (i += 1) gpa.free(npcs[i]);
    }
    for (def.npcs, 0..) |npc, i| {
        npcs[i] = try gpa.dupe(u8, npc);
        npc_filled = i + 1;
    }

    const id = try gpa.dupe(u8, def.id);
    errdefer gpa.free(id);
    const title = try gpa.dupe(u8, def.title);
    errdefer gpa.free(title);
    return .{
        .id = id,
        .title = title,
        .summary = try gpa.dupe(u8, def.summary),
        .beats = beats,
        .transitions = transitions,
        .npcs = npcs,
    };
}

fn freeScenes(gpa: std.mem.Allocator, scenes: []OwnedScene) void {
    for (scenes) |item| freeScene(gpa, item);
    gpa.free(scenes);
}

fn freeScene(gpa: std.mem.Allocator, item: OwnedScene) void {
    gpa.free(item.id);
    gpa.free(item.title);
    gpa.free(item.summary);
    for (item.beats) |beat| {
        gpa.free(beat.id);
        gpa.free(beat.prompt);
    }
    gpa.free(item.beats);
    for (item.transitions) |transition| freeTransition(gpa, transition);
    gpa.free(item.transitions);
    for (item.npcs) |npc| gpa.free(npc);
    gpa.free(item.npcs);
}

fn freeTransition(gpa: std.mem.Allocator, transition: OwnedTransition) void {
    gpa.free(transition.to);
    gpa.free(transition.label);
    if (transition.require_flag) |flag| gpa.free(flag);
    if (transition.require_fact_key) |key| gpa.free(key);
    if (transition.require_fact_value) |value| gpa.free(value);
}

pub fn sampleGraph() GraphDef {
    return .{
        .start = "gate",
        .scenes = &.{
            .{
                .id = "gate",
                .title = "Gate",
                .summary = "A locked iron gate.",
                .npcs = &.{"guard"},
                .beats = &.{
                    .{ .id = "arrive", .prompt = "Ask how they approach the gate." },
                    .{ .id = "inspect", .prompt = "Reveal the lock if they search." },
                },
                .transitions = &.{
                    .{ .to = "hall", .label = "enter", .require_flag = "unlocked" },
                },
            },
            .{
                .id = "hall",
                .title = "Hall",
                .summary = "A dusty hall beyond the gate.",
                .beats = &.{
                    .{ .id = "look", .prompt = "Describe the hall." },
                },
            },
        },
    };
}

fn testRng(ptr: *anyopaque) u64 {
    const seed: *u64 = @ptrCast(@alignCast(ptr));
    seed.* +%= 1;
    return seed.*;
}

test "session starts modular narrative state and a linear branch cursor" {
    const gpa = std.testing.allocator;
    var session = try Session.init(gpa, .{
        .graph = sampleGraph(),
        .channel = .c2c,
        .players = &.{.{ .id = "u1", .name = "Ada" }},
        .clocks = &.{.{ .id = "alarm", .max = 4 }},
        .seed = 7,
    });
    defer session.deinit();
    try std.testing.expectEqualStrings("gate", session.currentScene().id);
    try std.testing.expectEqual(Phase.lobby, session.phase());
    try std.testing.expectEqual(@as(u64, 1), session.branch.leaf_id);
}

test "timeout after close is rejected and first close wins" {
    const gpa = std.testing.allocator;
    var seed: u64 = 1;
    const rng: Rng = .{ .ptr = &seed, .next_u64 = testRng };
    var session = try Session.init(gpa, .{
        .graph = sampleGraph(),
        .channel = .group,
        .players = &.{
            .{ .id = "u1", .name = "Ada" },
            .{ .id = "u2", .name = "Bea" },
        },
    });
    defer session.deinit();
    var opened = try session.apply(.begin_collection, .{ .now_ms = 0 }, rng);
    defer opened.deinit(gpa);
    var closed = try session.apply(.close_collection, .{ .now_ms = 10 }, rng);
    defer closed.deinit(gpa);
    var late = try session.apply(.{ .submit_action = .{ .actor = "u1", .text = "late" } }, .{ .now_ms = 11 }, rng);
    defer late.deinit(gpa);
    try std.testing.expect(late.events.items[0] == .command_rejected);
    var stale = try session.apply(.{ .timer_fired = .{ .timer_id = 1, .generation = 1 } }, .{ .now_ms = 60_000 }, rng);
    defer stale.deinit(gpa);
    try std.testing.expect(stale.events.items[0] == .command_rejected);
}

test "flag-gated transition stays blocked until unlocked" {
    const gpa = std.testing.allocator;
    var session = try Session.init(gpa, .{
        .graph = sampleGraph(),
        .channel = .c2c,
        .players = &.{.{ .id = "u1", .name = "Ada" }},
    });
    defer session.deinit();
    try std.testing.expect(!session.transitionAllowed("hall"));
    try session.narrative.world.setFlag(gpa, "unlocked", true);
    try std.testing.expect(session.transitionAllowed("hall"));
}

test "commit_resolution writes narrative flags and does not write HP or roll totals" {
    const gpa = std.testing.allocator;
    var seed: u64 = 1;
    const rng: Rng = .{ .ptr = &seed, .next_u64 = testRng };
    var session = try Session.init(gpa, .{
        .graph = sampleGraph(),
        .channel = .c2c,
        .players = &.{.{ .id = "u1", .name = "Ada" }},
    });
    defer session.deinit();
    var opened = try session.apply(.begin_collection, .{ .now_ms = 0 }, rng);
    defer opened.deinit(gpa);
    var submitted = try session.apply(.{ .submit_action = .{ .actor = "u1", .text = "inspect lock" } }, .{ .now_ms = 1 }, rng);
    defer submitted.deinit(gpa);
    var interpreted = try session.apply(.{ .model_result = .{
        .kind = .interpret,
        .text = "{\"proposals\":[{\"actor\":\"u1\",\"intent\":\"inspect\"}]}",
    } }, .{ .now_ms = 2 }, rng);
    defer interpreted.deinit(gpa);
    try session.narrative.world.commitStat(gpa, "u1", "hp", 8);
    var committed = try session.apply(.{ .commit_resolution = .{
        .flags = &.{.{ .id = "unlocked", .value = true }},
        .scene = "hall",
    } }, .{ .now_ms = 3 }, rng);
    defer committed.deinit(gpa);
    try std.testing.expect(session.narrative.committed);
    try std.testing.expect(session.narrative.world.flagValue("unlocked"));
    try std.testing.expectEqual(@as(i32, 8), session.narrative.world.statValue("u1", "hp").?);
    try std.testing.expectEqual(@as(usize, 0), session.narrative.rolls.items.len);
}

test "decide does not mutate and replay applies recorded model events" {
    const gpa = std.testing.allocator;
    var seed: u64 = 1;
    const rng: Rng = .{ .ptr = &seed, .next_u64 = testRng };
    var session = try Session.init(gpa, .{
        .graph = sampleGraph(),
        .channel = .c2c,
        .players = &.{.{ .id = "u1", .name = "Ada" }},
    });
    defer session.deinit();

    var decided = try session.decide(.begin_collection, .{ .now_ms = 10 });
    defer decided.deinit(gpa);
    try std.testing.expectEqual(Phase.lobby, session.phase());
    try std.testing.expect(decided.events.items[0] == .collection_opened);

    var opened = try session.apply(.begin_collection, .{ .now_ms = 10 }, rng);
    defer opened.deinit(gpa);
    var replayed = try Session.init(gpa, .{
        .graph = sampleGraph(),
        .channel = .c2c,
        .players = &.{.{ .id = "u1", .name = "Ada" }},
    });
    defer replayed.deinit();
    try replayed.replay(opened.events.items);
    try std.testing.expectEqual(Phase.action_collection, replayed.phase());
    try replayed.applyEvent(.{ .model_recorded = .{
        .kind = .narrate,
        .text = "{\"public\":\"Recorded line.\",\"private\":[]}",
        .fallback = false,
        .now_ms = 11,
    } });
    try std.testing.expectEqualStrings("Recorded line.", replayed.narrative.narration.items);
}

// Turn queue for QQ C2C and Group sessions.
pub const max_c2c_players: usize = 1;
pub const max_group_players: usize = 12;
pub const max_name_len: usize = 64;

pub const Channel = enum {
    c2c,
    group,
};

pub const max_bio_len: usize = 240;

pub const PlayerDef = struct {
    id: []const u8,
    name: []const u8,
    biography: []const u8 = "",
};

pub const Player = struct {
    id: []u8,
    name: []u8,
    biography: []u8,
};

pub const QueueError = error{
    InvalidId,
    InvalidName,
    EmptyQueue,
    TooManyPlayers,
    DuplicatePlayer,
    UnknownPlayer,
    ChannelMismatch,
    OutOfMemory,
};

pub const TurnQueue = struct {
    channel: Channel,
    players: std.ArrayList(Player) = .empty,
    cursor: usize = 0,
    round: u32 = 1,

    pub fn deinit(self: *TurnQueue, gpa: std.mem.Allocator) void {
        for (self.players.items) |player| {
            gpa.free(player.id);
            gpa.free(player.name);
            gpa.free(player.biography);
        }
        self.players.deinit(gpa);
        self.* = .{ .channel = self.channel };
    }

    pub fn maxPlayers(self: TurnQueue) usize {
        return switch (self.channel) {
            .c2c => max_c2c_players,
            .group => max_group_players,
        };
    }

    pub fn current(self: *const TurnQueue) ?*const Player {
        if (self.players.items.len == 0) return null;
        return &self.players.items[self.cursor];
    }

    pub fn find(self: *const TurnQueue, id: []const u8) ?*const Player {
        for (self.players.items) |*player| {
            if (std.mem.eql(u8, player.id, id)) return player;
        }
        return null;
    }

    pub fn contains(self: *const TurnQueue, id: []const u8) bool {
        return self.find(id) != null;
    }

    pub fn enqueue(self: *TurnQueue, gpa: std.mem.Allocator, def: PlayerDef) QueueError!void {
        try validatePlayer(def);
        if (self.contains(def.id)) return error.DuplicatePlayer;
        if (self.players.items.len >= self.maxPlayers()) {
            return if (self.channel == .c2c) error.ChannelMismatch else error.TooManyPlayers;
        }
        const id = try gpa.dupe(u8, def.id);
        errdefer gpa.free(id);
        const name = try gpa.dupe(u8, def.name);
        errdefer gpa.free(name);
        const biography = try gpa.dupe(u8, def.biography);
        errdefer gpa.free(biography);
        try self.players.append(gpa, .{ .id = id, .name = name, .biography = biography });
    }

    pub fn remove(self: *TurnQueue, gpa: std.mem.Allocator, id: []const u8) QueueError!void {
        const index = self.indexOf(id) orelse return error.UnknownPlayer;
        const player = self.players.items[index];
        gpa.free(player.id);
        gpa.free(player.name);
        gpa.free(player.biography);
        _ = self.players.orderedRemove(index);
        if (self.players.items.len == 0) {
            self.cursor = 0;
            return;
        }
        if (self.cursor > index) self.cursor -= 1;
        if (self.cursor >= self.players.items.len) self.cursor = 0;
    }

    pub fn advance(self: *TurnQueue) QueueError!void {
        if (self.players.items.len == 0) return error.EmptyQueue;
        self.cursor += 1;
        if (self.cursor >= self.players.items.len) {
            self.cursor = 0;
            self.round += 1;
        }
    }

    pub fn skip(self: *TurnQueue) QueueError!void {
        try self.advance();
    }

    fn indexOf(self: *const TurnQueue, id: []const u8) ?usize {
        for (self.players.items, 0..) |player, i| {
            if (std.mem.eql(u8, player.id, id)) return i;
        }
        return null;
    }
};

pub fn validatePlayer(def: PlayerDef) QueueError!void {
    if (!scene.validId(def.id)) return error.InvalidId;
    if (def.name.len == 0 or def.name.len > max_name_len) return error.InvalidName;
    for (def.name) |c| {
        if (c < 0x20) return error.InvalidName;
    }
    if (def.biography.len > max_bio_len) return error.InvalidName;
}

pub fn initQueue(
    gpa: std.mem.Allocator,
    channel: Channel,
    players: []const PlayerDef,
) QueueError!TurnQueue {
    if (players.len == 0) return error.EmptyQueue;
    var queue: TurnQueue = .{ .channel = channel };
    errdefer queue.deinit(gpa);
    if (channel == .c2c and players.len != 1) return error.ChannelMismatch;
    for (players) |player| try queue.enqueue(gpa, player);
    return queue;
}

test "C2C queue holds a single player" {
    const gpa = std.testing.allocator;
    var queue = try initQueue(gpa, .c2c, &.{.{ .id = "u1", .name = "Ada" }});
    defer queue.deinit(gpa);
    try std.testing.expectEqualStrings("u1", queue.current().?.id);
    try queue.advance();
    try std.testing.expectEqualStrings("u1", queue.current().?.id);
    try std.testing.expectEqual(@as(u32, 2), queue.round);
    try std.testing.expectError(error.ChannelMismatch, queue.enqueue(gpa, .{ .id = "u2", .name = "Bea" }));
}

test "Group queue rotates and wraps rounds" {
    const gpa = std.testing.allocator;
    var queue = try initQueue(gpa, .group, &.{
        .{ .id = "u1", .name = "Ada" },
        .{ .id = "u2", .name = "Bea" },
        .{ .id = "u3", .name = "Cy" },
    });
    defer queue.deinit(gpa);
    try std.testing.expectEqualStrings("u1", queue.current().?.id);
    try queue.advance();
    try std.testing.expectEqualStrings("u2", queue.current().?.id);
    try queue.skip();
    try std.testing.expectEqualStrings("u3", queue.current().?.id);
    try queue.advance();
    try std.testing.expectEqualStrings("u1", queue.current().?.id);
    try std.testing.expectEqual(@as(u32, 2), queue.round);
}

test "Group queue rejects a thirteenth player" {
    const gpa = std.testing.allocator;
    var queue = try initQueue(gpa, .group, &.{.{ .id = "p0", .name = "P0" }});
    defer queue.deinit(gpa);
    var i: usize = 1;
    while (i < max_group_players) : (i += 1) {
        var id_buf: [8]u8 = undefined;
        var name_buf: [8]u8 = undefined;
        const id = try std.fmt.bufPrint(&id_buf, "p{d}", .{i});
        const name = try std.fmt.bufPrint(&name_buf, "P{d}", .{i});
        try queue.enqueue(gpa, .{ .id = id, .name = name });
    }
    try std.testing.expectError(error.TooManyPlayers, queue.enqueue(gpa, .{ .id = "px", .name = "Px" }));
}
