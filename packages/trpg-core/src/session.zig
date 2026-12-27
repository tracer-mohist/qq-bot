//! QQ-independent game aggregate.
//!
//! `decide` validates a command and records events, including dice rolls and
//! injected timestamps. `apply` is the pure event reducer. Replay feeds
//! recorded events to `apply` and never rerolls. The engine never reads wall
//! time, never draws OS entropy, and never performs I/O.

const std = @import("std");
const rng_mod = @import("rng.zig");
const dice = @import("dice.zig");
const effect = @import("effect.zig");
const item = @import("item.zig");
const character = @import("character.zig");
const check = @import("check.zig");
const history = @import("history");

pub const max_characters: u8 = 8;
pub const max_actions: u8 = 8;
pub const max_tasks: u8 = 16;
pub const max_crises: u8 = 8;
pub const max_action_len: u8 = 80;
pub const action_timeout_ms: u32 = 60_000;

pub const Phase = enum {
    lobby,
    character_creation,
    prologue,
    action_collection,
    resolution,
    narration,
    ending,
};

pub const TaskStatus = enum {
    pending,
    active,
    complete,
    failed,
};

pub const Task = struct {
    id: []const u8,
    status: TaskStatus = .pending,
};

pub const Crisis = struct {
    id: []const u8,
    declared: bool = false,
    resolved: bool = false,
};

pub const Action = struct {
    actor_id: []const u8,
    text: []const u8,
};

pub const Catalog = struct {
    characters: []const character.Definition = &.{},
    effects: []const effect.Definition = &.{},
    items: []const item.Definition = &.{},
    /// Scenario override. `0` keeps the default 80-character action limit.
    action_limit: u8 = 0,
    /// Scenario override. `0` keeps the default 60-second collection timeout.
    timeout_ms: u32 = 0,

    pub fn actionLimit(self: Catalog) u8 {
        return if (self.action_limit == 0) max_action_len else self.action_limit;
    }

    pub fn actionTimeoutMs(self: Catalog) u32 {
        return if (self.timeout_ms == 0) action_timeout_ms else self.timeout_ms;
    }
};

pub const Clock = struct {
    now_ms: u64,
};

pub const TimerKind = enum {
    turn_timeout,
    dying_window,
};

pub const ArmTimer = struct {
    timer_id: u32,
    kind: TimerKind,
    fire_at_ms: u64,
    generation: u32,
    round_id: u16,
};

pub const CancelTimer = struct {
    timer_id: u32,
    generation: u32,
};

/// Intents only. The host arms real timers and performs I/O after commit.
pub const Effect = union(enum) {
    arm_timer: ArmTimer,
    cancel_timer: CancelTimer,
};

pub const Decision = struct {
    events: []Event,
    effects: []Effect,
};

pub const ApplyResult = Decision;

pub const Command = union(enum) {
    begin_character_creation,
    add_character: []const u8,
    begin_prologue,
    begin_action_collection,
    submit_action: Action,
    timeout_actions,
    timer_fired: TimerFired,
    leave: []const u8,
    declare_crisis: []const u8,
    begin_resolution,
    resolve_check: CheckCommand,
    grow_skill: GrowCommand,
    harm: HarmCommand,
    rescue: RescueCommand,
    use_item: ItemCommand,
    apply_effect: EffectCommand,
    set_task: Task,
    propose_tool_state: ToolProposal,
    roll_dice: []const u8,
    finish_resolution,
    finish_narration,
    end_game,
};

pub const ToolProposal = struct {
    name: []const u8,
    payload: []const u8,
};

pub const TimerFired = struct {
    timer_id: u32,
    generation: u32,
};

pub const CheckCommand = struct {
    actor_id: []const u8,
    target: i16,
    advantage: bool = false,
    disadvantage: bool = false,
};

pub const GrowCommand = struct {
    actor_id: []const u8,
    skill: []const u8,
};

pub const HarmCommand = struct {
    actor_id: []const u8,
    hp: i16 = 0,
    san: i16 = 0,
};

pub const RescueCommand = struct {
    actor_id: []const u8,
    hp: i16 = 0,
    san: i16 = 0,
};

pub const ItemCommand = struct {
    actor_id: []const u8,
    item_id: []const u8,
};

pub const EffectCommand = struct {
    actor_id: []const u8,
    effect_id: []const u8,
};

pub const EventBody = union(enum) {
    phase_changed: Phase,
    character_added: []const u8,
    action_accepted: Action,
    actions_timed_out,
    collection_opened: CollectionOpened,
    actor_left: []const u8,
    crisis_declared: []const u8,
    check_resolved: ResolvedCheck,
    growth_resolved: ResolvedGrowth,
    harm_applied: HarmEvent,
    rescued: RescueEvent,
    died: []const u8,
    item_used: ItemUsed,
    effect_applied: EffectApplied,
    task_updated: Task,
    tool_state_committed: ToolProposal,
    dice_rolled: DiceRolled,
    round_committed: RoundCommitted,
    game_ended,
};

pub const Event = struct {
    at_ms: u64,
    body: EventBody,
};

pub const CollectionOpened = struct {
    generation: u32,
    fire_at_ms: u64,
};

pub const RescueEvent = struct {
    actor_id: []const u8,
    hp: i16,
    san: i16,
    dying: bool,
};

pub const ItemUsed = struct {
    actor_id: []const u8,
    item_id: []const u8,
    result: item.UseResult,
};

pub const EffectApplied = struct {
    actor_id: []const u8,
    effect_id: []const u8,
};

pub const RoundCommitted = struct {
    round: u16,
    died: []const []const u8 = &.{},
};

pub const ResolvedCheck = struct {
    actor_id: []const u8,
    result: check.EventResult,
};

pub const ResolvedGrowth = struct {
    actor_id: []const u8,
    skill: []const u8,
    result: check.GrowthResult,
    new_value: u8,
};

/// Recorded arbitrary dice roll. Replay applies this payload and never rerolls.
pub const DiceRolled = struct {
    expr: []const u8,
    result: dice.Roll,
    rng_after: rng_mod.State,
};

pub const HarmEvent = struct {
    actor_id: []const u8,
    hp: i16,
    san: i16,
    dying: bool,
    dead: bool,
};

pub const Error = error{
    WrongPhase,
    UnknownActor,
    UnknownCharacter,
    DuplicateCharacter,
    CharacterCapacity,
    ActionTooLong,
    EmptyAction,
    DuplicateAction,
    CollectionClosed,
    StaleTimer,
    CrisisCapacity,
    CrisisAlreadyDeclared,
    CrisisNotDeclared,
    UnknownCrisis,
    TaskCapacity,
    UnknownSkill,
    NotDying,
    AlreadyDead,
    RoundOpen,
    InvalidToolProposal,
    GamePaused,
} || character.Error || effect.ApplyError || item.Error || dice.EvalError || history.Error || std.mem.Allocator.Error;

pub const Game = struct {
    allocator: std.mem.Allocator,
    catalog: Catalog,
    rng: rng_mod.Rng,
    phase: Phase = .lobby,
    round: u16 = 0,
    elapsed_rounds: u16 = 0,
    actors: [max_characters]character.Instance = undefined,
    actor_len: u8 = 0,
    actions: [max_actions]Action = undefined,
    action_len: u8 = 0,
    tasks: [max_tasks]Task = undefined,
    task_len: u8 = 0,
    crises: [max_crises]Crisis = undefined,
    crisis_len: u8 = 0,
    collection_closed: bool = false,
    last_tool_name: []const u8 = "",
    last_tool_payload: []const u8 = "",
    last_roll_expr: []const u8 = "",
    last_roll: ?dice.Roll = null,
    history: history.Tree = undefined,
    paused: bool = false,
    is_group: bool = false,
    host_id: []const u8 = "",
    turn_timer_id: u32 = 1,
    turn_timer_generation: u32 = 0,
    owned: std.ArrayList([]u8) = .empty,
    checkpoints: std.ArrayList(SavedGame) = .empty,

    pub fn init(allocator: std.mem.Allocator, catalog: Catalog, seed: u64) Game {
        return .{
            .allocator = allocator,
            .catalog = catalog,
            .rng = rng_mod.Rng.init(seed),
            .history = history.Tree.init(allocator),
        };
    }

    pub fn deinit(self: *Game) void {
        self.history.deinit();
        for (self.checkpoints.items) |saved| saved.deinit(self.allocator);
        self.checkpoints.deinit(self.allocator);
        for (self.owned.items) |text| self.allocator.free(text);
        self.owned.deinit(self.allocator);
    }

    pub fn rngState(self: Game) rng_mod.State {
        return self.rng.save();
    }

    pub fn restoreRng(self: *Game, state: rng_mod.State) void {
        self.rng = rng_mod.Rng.restore(state);
    }

    /// Bind group/C2C identity used by checkpoint fork authorization.
    pub fn bindHost(self: *Game, is_group: bool, host_id: []const u8) Error!void {
        self.is_group = is_group;
        self.host_id = if (host_id.len == 0) "" else try self.own(host_id);
    }

    /// Validate `command` and record events. Dice rolls happen here and are
    /// stored on the events. Game state is not mutated.
    pub fn decide(
        self: *const Game,
        command: Command,
        clock: Clock,
        rng: *rng_mod.Rng,
    ) Error!Decision {
        var events: std.ArrayList(Event) = .empty;
        errdefer events.deinit(self.allocator);
        var effects: std.ArrayList(Effect) = .empty;
        errdefer effects.deinit(self.allocator);

        if (self.paused) return error.GamePaused;

        switch (command) {
            .begin_character_creation => {
                try self.expectPhase(.lobby);
                try self.emitPhase(&events, clock, .character_creation);
            },
            .add_character => |id| {
                try self.expectPhase(.character_creation);
                try self.validateAddCharacter(id);
                try events.append(self.allocator, stamp(clock, .{ .character_added = id }));
            },
            .begin_prologue => {
                try self.expectPhase(.character_creation);
                if (self.actor_len == 0) return error.UnknownActor;
                try self.emitPhase(&events, clock, .prologue);
            },
            .begin_action_collection => {
                if (self.phase != .prologue and self.phase != .narration) return error.WrongPhase;
                try self.decideOpenCollection(&events, &effects, clock);
            },
            .submit_action => |action| {
                try self.expectPhase(.action_collection);
                try self.validateAction(action);
                try events.append(self.allocator, stamp(clock, .{ .action_accepted = action }));
            },
            .timeout_actions => {
                try self.expectPhase(.action_collection);
                try self.decideCloseCollection(&events, &effects, clock);
            },
            .timer_fired => |fired| {
                // Stale, canceled, or duplicate firings are ignored.
                const live = self.phase == .action_collection and !self.collection_closed and
                    fired.timer_id == self.turn_timer_id and fired.generation == self.turn_timer_generation;
                if (live) try self.decideCloseCollection(&events, &effects, clock);
            },
            .leave => |actor_id| {
                if (self.phase == .lobby or self.phase == .ending) return error.WrongPhase;
                _ = try self.findActorConst(actor_id);
                try events.append(self.allocator, stamp(clock, .{ .actor_left = actor_id }));
            },
            .declare_crisis => |id| {
                if (self.phase != .action_collection and self.phase != .prologue) return error.WrongPhase;
                try self.validateCrisis(id);
                try events.append(self.allocator, stamp(clock, .{ .crisis_declared = id }));
            },
            .begin_resolution => {
                try self.expectPhase(.action_collection);
                try self.requireDeclaredCrises();
                if (!self.collection_closed) try self.decideCloseCollection(&events, &effects, clock);
                try self.emitPhase(&events, clock, .resolution);
            },
            .resolve_check => |payload| {
                try self.expectPhase(.resolution);
                try events.append(self.allocator, stamp(clock, .{
                    .check_resolved = try self.decideCheck(payload, rng),
                }));
            },
            .grow_skill => |payload| {
                try self.expectPhase(.resolution);
                try events.append(self.allocator, stamp(clock, .{
                    .growth_resolved = try self.decideGrowth(payload, rng),
                }));
            },
            .harm => |payload| {
                try self.expectPhase(.resolution);
                try events.append(self.allocator, stamp(clock, .{
                    .harm_applied = try self.decideHarm(payload),
                }));
            },
            .rescue => |payload| {
                try self.expectPhase(.resolution);
                try events.append(self.allocator, stamp(clock, .{
                    .rescued = try self.decideRescue(payload),
                }));
            },
            .use_item => |payload| {
                try self.expectPhase(.resolution);
                try events.append(self.allocator, stamp(clock, .{
                    .item_used = try self.decideUseItem(payload),
                }));
            },
            .apply_effect => |payload| {
                try self.expectPhase(.resolution);
                _ = try self.findActorConst(payload.actor_id);
                if (effect.findDef(self.catalog.effects, payload.effect_id) == null) return error.UnknownEffect;
                try events.append(self.allocator, stamp(clock, .{ .effect_applied = .{
                    .actor_id = payload.actor_id,
                    .effect_id = payload.effect_id,
                } }));
            },
            .set_task => |task| {
                if (self.phase == .lobby or self.phase == .ending) return error.WrongPhase;
                try events.append(self.allocator, stamp(clock, .{ .task_updated = task }));
            },
            .propose_tool_state => |proposal| {
                if (self.phase == .lobby or self.phase == .ending) return error.WrongPhase;
                if (proposal.name.len == 0 or proposal.payload.len == 0) return error.InvalidToolProposal;
                try events.append(self.allocator, stamp(clock, .{ .tool_state_committed = proposal }));
            },
            .roll_dice => |expr| {
                if (self.phase == .lobby or self.phase == .ending) return error.WrongPhase;
                try events.append(self.allocator, stamp(clock, .{
                    .dice_rolled = try self.decideRoll(expr, rng),
                }));
            },
            .finish_resolution => {
                try self.expectPhase(.resolution);
                try self.decideFinishResolution(&events, clock);
            },
            .finish_narration => {
                try self.expectPhase(.narration);
                try self.decideOpenCollection(&events, &effects, clock);
            },
            .end_game => {
                if (self.phase == .ending) return error.WrongPhase;
                if (self.phase == .action_collection and !self.collection_closed) {
                    try self.decideCloseCollection(&events, &effects, clock);
                }
                try self.emitPhase(&events, clock, .ending);
                try events.append(self.allocator, stamp(clock, .game_ended));
            },
        }

        return .{
            .events = try events.toOwnedSlice(self.allocator),
            .effects = try effects.toOwnedSlice(self.allocator),
        };
    }

    /// Apply one recorded event. Does not roll dice or read a clock.
    pub fn applyEvent(self: *Game, event: Event) Error!void {
        switch (event.body) {
            .phase_changed => |phase| self.phase = phase,
            .character_added => |id| try self.addCharacter(id),
            .action_accepted => |action| try self.storeAction(action),
            .actions_timed_out => self.collection_closed = true,
            .collection_opened => |opened| {
                self.action_len = 0;
                self.collection_closed = false;
                self.clearCrisisFlags();
                self.turn_timer_generation = opened.generation;
                self.phase = .action_collection;
            },
            .actor_left => |actor_id| self.dropActions(actor_id),
            .crisis_declared => |id| try self.storeCrisis(id),
            .check_resolved => {},
            .growth_resolved => |growth| try self.applyGrowth(growth),
            .harm_applied => |harm| try self.applyHarmEvent(harm),
            .rescued => |rescue| try self.applyRescue(rescue),
            .died => |actor_id| {
                const actor = try self.findActor(actor_id);
                actor.dead = true;
                actor.dying.active = false;
            },
            .item_used => |used| try self.applyItemUsed(used),
            .effect_applied => |applied| {
                const actor = try self.findActor(applied.actor_id);
                try effect.apply(&actor.effects, self.catalog.effects, applied.effect_id);
            },
            .task_updated => |task| try self.storeTask(task),
            .tool_state_committed => |proposal| try self.storeToolProposal(proposal),
            .dice_rolled => |rolled| try self.storeDiceRoll(rolled),
            .round_committed => |committed| {
                try self.applyRound(committed);
                try self.recordCheckpoint("round committed");
            },
            .game_ended => {
                self.phase = .ending;
                try self.recordCheckpoint("ending");
            },
        }
    }

    pub fn applyEvents(self: *Game, events: []const Event) Error!void {
        for (events) |event| try self.applyEvent(event);
    }

    /// Replay recorded events. Never rerolls and never consults `rng`.
    pub fn replay(self: *Game, events: []const Event) Error!void {
        try self.applyEvents(events);
    }

    /// Decide, then apply the recorded events. Hosts persist `Decision.events`.
    pub fn transact(
        self: *Game,
        command: Command,
        clock: Clock,
        rng: *rng_mod.Rng,
    ) Error!Decision {
        const decision = try self.decide(command, clock, rng);
        errdefer freeResult(self.allocator, decision);
        try self.applyEvents(decision.events);
        self.rng = rng.*;
        return decision;
    }

    fn expectPhase(self: Game, phase: Phase) Error!void {
        if (self.phase != phase) return error.WrongPhase;
    }

    fn emitPhase(self: *const Game, events: *std.ArrayList(Event), clock: Clock, phase: Phase) Error!void {
        try events.append(self.allocator, stamp(clock, .{ .phase_changed = phase }));
    }

    fn validateAddCharacter(self: *const Game, id: []const u8) Error!void {
        if (self.actor_len >= max_characters) return error.CharacterCapacity;
        const def_index = findCharacterDef(self.catalog.characters, id) orelse return error.UnknownCharacter;
        var i: u8 = 0;
        while (i < self.actor_len) : (i += 1) {
            if (self.actors[i].def_index == def_index) return error.DuplicateCharacter;
        }
    }

    fn addCharacter(self: *Game, id: []const u8) Error!void {
        try self.validateAddCharacter(id);
        const def_index = findCharacterDef(self.catalog.characters, id).?;
        self.actors[self.actor_len] = try character.instantiate(def_index, self.catalog.characters[def_index]);
        self.actor_len += 1;
    }

    fn decideOpenCollection(
        self: *const Game,
        events: *std.ArrayList(Event),
        effects: *std.ArrayList(Effect),
        clock: Clock,
    ) Error!void {
        const generation = self.turn_timer_generation + 1;
        const fire_at_ms = clock.now_ms + self.catalog.actionTimeoutMs();
        try events.append(self.allocator, stamp(clock, .{ .collection_opened = .{
            .generation = generation,
            .fire_at_ms = fire_at_ms,
        } }));
        try self.emitPhase(events, clock, .action_collection);
        try effects.append(self.allocator, .{ .arm_timer = .{
            .timer_id = self.turn_timer_id,
            .kind = .turn_timeout,
            .fire_at_ms = fire_at_ms,
            .generation = generation,
            .round_id = self.round,
        } });
    }

    fn decideCloseCollection(
        self: *const Game,
        events: *std.ArrayList(Event),
        effects: *std.ArrayList(Effect),
        clock: Clock,
    ) Error!void {
        if (self.collection_closed) return error.CollectionClosed;
        try events.append(self.allocator, stamp(clock, .actions_timed_out));
        try effects.append(self.allocator, .{ .cancel_timer = .{
            .timer_id = self.turn_timer_id,
            .generation = self.turn_timer_generation,
        } });
    }

    fn validateAction(self: *const Game, action: Action) Error!void {
        if (self.collection_closed) return error.CollectionClosed;
        if (action.text.len == 0) return error.EmptyAction;
        if (action.text.len > self.catalog.actionLimit()) return error.ActionTooLong;
        _ = try self.findActorConst(action.actor_id);
        var i: u8 = 0;
        while (i < self.action_len) : (i += 1) {
            if (std.mem.eql(u8, self.actions[i].actor_id, action.actor_id)) return error.DuplicateAction;
        }
        if (self.action_len >= max_actions) return error.CharacterCapacity;
    }

    fn storeAction(self: *Game, action: Action) Error!void {
        const owned_id = try self.own(action.actor_id);
        const owned_text = try self.own(action.text);
        self.actions[self.action_len] = .{ .actor_id = owned_id, .text = owned_text };
        self.action_len += 1;
    }

    fn dropActions(self: *Game, actor_id: []const u8) void {
        var i: u8 = 0;
        while (i < self.action_len) {
            if (!std.mem.eql(u8, self.actions[i].actor_id, actor_id)) {
                i += 1;
                continue;
            }
            self.actions[i] = self.actions[self.action_len - 1];
            self.action_len -= 1;
        }
    }

    fn validateCrisis(self: *const Game, id: []const u8) Error!void {
        var i: u8 = 0;
        while (i < self.crisis_len) : (i += 1) {
            if (!std.mem.eql(u8, self.crises[i].id, id)) continue;
            if (self.crises[i].declared) return error.CrisisAlreadyDeclared;
            return;
        }
        if (self.crisis_len >= max_crises) return error.CrisisCapacity;
    }

    fn storeCrisis(self: *Game, id: []const u8) Error!void {
        var i: u8 = 0;
        while (i < self.crisis_len) : (i += 1) {
            if (!std.mem.eql(u8, self.crises[i].id, id)) continue;
            self.crises[i].declared = true;
            return;
        }
        const owned = try self.own(id);
        self.crises[self.crisis_len] = .{ .id = owned, .declared = true };
        self.crisis_len += 1;
    }

    fn requireDeclaredCrises(self: Game) Error!void {
        var i: u8 = 0;
        while (i < self.crisis_len) : (i += 1) {
            if (!self.crises[i].declared and !self.crises[i].resolved) return error.CrisisNotDeclared;
        }
    }

    fn clearCrisisFlags(self: *Game) void {
        var i: u8 = 0;
        while (i < self.crisis_len) : (i += 1) {
            if (self.crises[i].resolved) continue;
            self.crises[i].declared = false;
        }
    }

    fn decideCheck(self: *const Game, payload: CheckCommand, rng: *rng_mod.Rng) Error!ResolvedCheck {
        const actor = try self.findActorConst(payload.actor_id);
        if (actor.dead) return error.AlreadyDead;
        const mode = check.cancelMode(payload.advantage, payload.disadvantage);
        const bonus = effect.checkBonus(actor.effects, self.catalog.effects);
        return .{
            .actor_id = payload.actor_id,
            .result = check.event(rng, payload.target + bonus, mode, self.elapsed_rounds),
        };
    }

    fn decideGrowth(self: *const Game, payload: GrowCommand, rng: *rng_mod.Rng) Error!ResolvedGrowth {
        const actor = try self.findActorConst(payload.actor_id);
        const def = self.catalog.characters[actor.def_index];
        const skill_index = character.findSkill(def, payload.skill) orelse return error.UnknownSkill;
        const current = try character.skillValue(actor.*, skill_index);
        const result = check.growth(rng, current);
        var new_value = current;
        if (result.success and current < 100) new_value = current + 1;
        return .{
            .actor_id = payload.actor_id,
            .skill = payload.skill,
            .result = result,
            .new_value = new_value,
        };
    }

    fn applyGrowth(self: *Game, growth: ResolvedGrowth) Error!void {
        const actor = try self.findActor(growth.actor_id);
        const def = self.catalog.characters[actor.def_index];
        const skill_index = character.findSkill(def, growth.skill) orelse return error.UnknownSkill;
        try character.setSkill(actor, skill_index, growth.new_value);
    }

    fn decideHarm(self: *const Game, payload: HarmCommand) Error!HarmEvent {
        const actor = try self.findActorConst(payload.actor_id);
        var preview = actor.*;
        const def = self.catalog.characters[preview.def_index];
        const result = try character.applyHarm(def, &preview, .{ .hp = payload.hp, .san = payload.san });
        return .{
            .actor_id = payload.actor_id,
            .hp = result.hp,
            .san = result.san,
            .dying = preview.dying.active,
            .dead = preview.dead,
        };
    }

    fn applyHarmEvent(self: *Game, harm: HarmEvent) Error!void {
        const actor = try self.findActor(harm.actor_id);
        actor.hp = harm.hp;
        actor.san = harm.san;
        actor.dying.active = harm.dying;
        actor.dying.hp_zero = harm.hp <= 0;
        actor.dying.san_zero = harm.san <= 0;
        if (harm.dying and actor.dying.rounds_left == 0) actor.dying.rounds_left = 1;
        if (!harm.dying) actor.dying = .{};
        actor.dead = harm.dead;
    }

    fn decideRescue(self: *const Game, payload: RescueCommand) Error!RescueEvent {
        const actor = try self.findActorConst(payload.actor_id);
        if (actor.dead) return error.AlreadyDead;
        if (!actor.dying.active) return error.NotDying;
        var preview = actor.*;
        const def = self.catalog.characters[preview.def_index];
        _ = try character.heal(def, &preview, .{ .hp = payload.hp, .san = payload.san });
        return .{
            .actor_id = payload.actor_id,
            .hp = preview.hp,
            .san = preview.san,
            .dying = preview.dying.active,
        };
    }

    fn applyRescue(self: *Game, rescue: RescueEvent) Error!void {
        const actor = try self.findActor(rescue.actor_id);
        actor.hp = rescue.hp;
        actor.san = rescue.san;
        if (!rescue.dying) actor.dying = .{};
    }

    fn decideUseItem(self: *const Game, payload: ItemCommand) Error!ItemUsed {
        const actor = try self.findActorConst(payload.actor_id);
        var bag = actor.bag;
        const used = try item.use(&bag, self.catalog.items, payload.item_id);
        return .{
            .actor_id = payload.actor_id,
            .item_id = payload.item_id,
            .result = used,
        };
    }

    fn applyItemUsed(self: *Game, used: ItemUsed) Error!void {
        const actor = try self.findActor(used.actor_id);
        _ = try item.use(&actor.bag, self.catalog.items, used.item_id);
        if (used.result.effect_id) |effect_id| {
            try effect.apply(&actor.effects, self.catalog.effects, effect_id);
        }
    }

    fn storeToolProposal(self: *Game, proposal: ToolProposal) Error!void {
        self.last_tool_name = try self.own(proposal.name);
        self.last_tool_payload = try self.own(proposal.payload);
    }

    fn decideRoll(self: *const Game, expr: []const u8, rng: *rng_mod.Rng) Error!DiceRolled {
        _ = self;
        const parsed = try dice.parse(expr);
        const result = try dice.evaluate(rng, parsed);
        return .{
            .expr = expr,
            .result = result,
            .rng_after = rng.save(),
        };
    }

    fn storeDiceRoll(self: *Game, rolled: DiceRolled) Error!void {
        self.last_roll_expr = try self.own(rolled.expr);
        self.last_roll = rolled.result;
        self.restoreRng(rolled.rng_after);
    }

    fn storeTask(self: *Game, task: Task) Error!void {
        var i: u8 = 0;
        while (i < self.task_len) : (i += 1) {
            if (!std.mem.eql(u8, self.tasks[i].id, task.id)) continue;
            self.tasks[i].status = task.status;
            return;
        }
        if (self.task_len >= max_tasks) return error.TaskCapacity;
        const owned = try self.own(task.id);
        self.tasks[self.task_len] = .{ .id = owned, .status = task.status };
        self.task_len += 1;
    }

    fn decideFinishResolution(self: *const Game, events: *std.ArrayList(Event), clock: Clock) Error!void {
        var i: u8 = 0;
        while (i < self.actor_len) : (i += 1) {
            var preview = self.actors[i];
            const def = self.catalog.characters[preview.def_index];
            const ticked = effect.tick(&preview.effects, self.catalog.effects);
            if (ticked.hp_delta < 0 or ticked.san_delta < 0) {
                _ = try character.applyHarm(def, &preview, .{
                    .hp = if (ticked.hp_delta < 0) -ticked.hp_delta else 0,
                    .san = if (ticked.san_delta < 0) -ticked.san_delta else 0,
                });
            }
            if (ticked.hp_delta > 0 or ticked.san_delta > 0) {
                _ = try character.heal(def, &preview, .{
                    .hp = if (ticked.hp_delta > 0) ticked.hp_delta else 0,
                    .san = if (ticked.san_delta > 0) ticked.san_delta else 0,
                });
            }
            if (character.tickDying(&preview)) {
                try events.append(self.allocator, stamp(clock, .{ .died = def.id }));
            }
        }
        try events.append(self.allocator, stamp(clock, .{ .round_committed = .{
            .round = self.round + 1,
        } }));
        try self.emitPhase(events, clock, .narration);
    }

    fn applyRound(self: *Game, committed: RoundCommitted) Error!void {
        var i: u8 = 0;
        while (i < self.actor_len) : (i += 1) {
            const actor = &self.actors[i];
            const def = self.catalog.characters[actor.def_index];
            const ticked = effect.tick(&actor.effects, self.catalog.effects);
            if (ticked.hp_delta < 0 or ticked.san_delta < 0) {
                _ = try character.applyHarm(def, actor, .{
                    .hp = if (ticked.hp_delta < 0) -ticked.hp_delta else 0,
                    .san = if (ticked.san_delta < 0) -ticked.san_delta else 0,
                });
            }
            if (ticked.hp_delta > 0 or ticked.san_delta > 0) {
                _ = try character.heal(def, actor, .{
                    .hp = if (ticked.hp_delta > 0) ticked.hp_delta else 0,
                    .san = if (ticked.san_delta > 0) ticked.san_delta else 0,
                });
            }
            _ = character.tickDying(actor);
        }
        var c: u8 = 0;
        while (c < self.crisis_len) : (c += 1) {
            if (self.crises[c].declared) self.crises[c].resolved = true;
        }
        self.round = committed.round;
        self.elapsed_rounds += 1;
        self.phase = .narration;
    }

    fn recordCheckpoint(self: *Game, text: []const u8) Error!void {
        const node_id = try self.history.append(self.history.head_id, &.{
            .{ .visibility = .public, .text = text },
        }, true);
        try self.checkpoints.append(self.allocator, try SavedGame.capture(self, node_id));
    }

    /// Restore the checkpoint game state into an independent instance and pause this original.
    /// Group forks require the host and confirmation. C2C forks require confirmation only.
    pub fn forkFromCheckpoint(self: *Game, checkpoint_id: u32, actor_id: []const u8, confirmed: bool) Error!Game {
        const is_host = self.host_id.len > 0 and std.mem.eql(u8, actor_id, self.host_id);
        try history.authorizeFork(self.is_group, is_host, confirmed);
        const saved = self.findCheckpoint(checkpoint_id) orelse return error.UnknownNode;
        var child = try saved.restore(self.allocator, self.catalog);
        errdefer child.deinit();
        child.history.deinit();
        child.history = try self.history.forkFromCheckpoint(checkpoint_id, confirmed);
        child.paused = false;
        child.is_group = self.is_group;
        if (self.host_id.len > 0) child.host_id = try child.own(self.host_id);
        self.paused = true;
        return child;
    }

    fn findCheckpoint(self: *const Game, node_id: u32) ?SavedGame {
        for (self.checkpoints.items) |saved| {
            if (saved.node_id == node_id) return saved;
        }
        return null;
    }

    fn findActor(self: *Game, id: []const u8) Error!*character.Instance {
        var i: u8 = 0;
        while (i < self.actor_len) : (i += 1) {
            const def = self.catalog.characters[self.actors[i].def_index];
            if (std.mem.eql(u8, def.id, id)) return &self.actors[i];
        }
        return error.UnknownActor;
    }

    fn findActorConst(self: *const Game, id: []const u8) Error!*const character.Instance {
        var i: u8 = 0;
        while (i < self.actor_len) : (i += 1) {
            const def = self.catalog.characters[self.actors[i].def_index];
            if (std.mem.eql(u8, def.id, id)) return &self.actors[i];
        }
        return error.UnknownActor;
    }

    fn own(self: *Game, text: []const u8) Error![]u8 {
        const copy = try self.allocator.dupe(u8, text);
        errdefer self.allocator.free(copy);
        try self.owned.append(self.allocator, copy);
        return copy;
    }
};

const SavedGame = struct {
    node_id: u32,
    rng: rng_mod.State,
    phase: Phase,
    round: u16,
    elapsed_rounds: u16,
    actors: [max_characters]character.Instance,
    actor_len: u8,
    actions: [max_actions]Action,
    action_len: u8,
    tasks: [max_tasks]Task,
    task_len: u8,
    crises: [max_crises]Crisis,
    crisis_len: u8,
    collection_closed: bool,
    last_tool_name: []const u8,
    last_tool_payload: []const u8,
    last_roll_expr: []const u8,
    last_roll: ?dice.Roll,
    turn_timer_id: u32,
    turn_timer_generation: u32,
    owned: std.ArrayList([]u8),

    fn capture(game: *const Game, node_id: u32) Error!SavedGame {
        var saved = SavedGame{
            .node_id = node_id,
            .rng = game.rng.save(),
            .phase = game.phase,
            .round = game.round,
            .elapsed_rounds = game.elapsed_rounds,
            .actors = game.actors,
            .actor_len = game.actor_len,
            .actions = undefined,
            .action_len = game.action_len,
            .tasks = undefined,
            .task_len = game.task_len,
            .crises = undefined,
            .crisis_len = game.crisis_len,
            .collection_closed = game.collection_closed,
            .last_tool_name = "",
            .last_tool_payload = "",
            .last_roll_expr = "",
            .last_roll = game.last_roll,
            .turn_timer_id = game.turn_timer_id,
            .turn_timer_generation = game.turn_timer_generation,
            .owned = .empty,
        };
        errdefer saved.deinit(game.allocator);
        var i: u8 = 0;
        while (i < game.action_len) : (i += 1) {
            saved.actions[i] = .{
                .actor_id = try saved.own(game.allocator, game.actions[i].actor_id),
                .text = try saved.own(game.allocator, game.actions[i].text),
            };
        }
        i = 0;
        while (i < game.task_len) : (i += 1) {
            saved.tasks[i] = .{
                .id = try saved.own(game.allocator, game.tasks[i].id),
                .status = game.tasks[i].status,
            };
        }
        i = 0;
        while (i < game.crisis_len) : (i += 1) {
            saved.crises[i] = .{
                .id = try saved.own(game.allocator, game.crises[i].id),
                .declared = game.crises[i].declared,
                .resolved = game.crises[i].resolved,
            };
        }
        if (game.last_tool_name.len > 0) saved.last_tool_name = try saved.own(game.allocator, game.last_tool_name);
        if (game.last_tool_payload.len > 0) saved.last_tool_payload = try saved.own(game.allocator, game.last_tool_payload);
        if (game.last_roll_expr.len > 0) saved.last_roll_expr = try saved.own(game.allocator, game.last_roll_expr);
        return saved;
    }

    fn restore(self: SavedGame, allocator: std.mem.Allocator, catalog: Catalog) Error!Game {
        var game = Game.init(allocator, catalog, 0);
        errdefer game.deinit();
        game.rng = rng_mod.Rng.restore(self.rng);
        game.phase = self.phase;
        game.round = self.round;
        game.elapsed_rounds = self.elapsed_rounds;
        game.actors = self.actors;
        game.actor_len = self.actor_len;
        game.action_len = self.action_len;
        game.task_len = self.task_len;
        game.crisis_len = self.crisis_len;
        game.collection_closed = self.collection_closed;
        game.turn_timer_id = self.turn_timer_id;
        game.turn_timer_generation = self.turn_timer_generation;
        var i: u8 = 0;
        while (i < self.action_len) : (i += 1) {
            game.actions[i] = .{
                .actor_id = try game.own(self.actions[i].actor_id),
                .text = try game.own(self.actions[i].text),
            };
        }
        i = 0;
        while (i < self.task_len) : (i += 1) {
            game.tasks[i] = .{
                .id = try game.own(self.tasks[i].id),
                .status = self.tasks[i].status,
            };
        }
        i = 0;
        while (i < self.crisis_len) : (i += 1) {
            game.crises[i] = .{
                .id = try game.own(self.crises[i].id),
                .declared = self.crises[i].declared,
                .resolved = self.crises[i].resolved,
            };
        }
        if (self.last_tool_name.len > 0) game.last_tool_name = try game.own(self.last_tool_name);
        if (self.last_tool_payload.len > 0) game.last_tool_payload = try game.own(self.last_tool_payload);
        if (self.last_roll_expr.len > 0) game.last_roll_expr = try game.own(self.last_roll_expr);
        game.last_roll = self.last_roll;
        return game;
    }

    fn own(self: *SavedGame, allocator: std.mem.Allocator, text: []const u8) Error![]u8 {
        const copy = try allocator.dupe(u8, text);
        errdefer allocator.free(copy);
        try self.owned.append(allocator, copy);
        return copy;
    }

    fn deinit(self: SavedGame, allocator: std.mem.Allocator) void {
        var owned = self.owned;
        for (owned.items) |text| allocator.free(text);
        owned.deinit(allocator);
    }
};

fn stamp(clock: Clock, body: EventBody) Event {
    return .{ .at_ms = clock.now_ms, .body = body };
}

pub fn findCharacterDef(defs: []const character.Definition, id: []const u8) ?u8 {
    for (defs, 0..) |def, index| {
        if (std.mem.eql(u8, def.id, id)) return @intCast(index);
    }
    return null;
}

pub fn freeEvents(allocator: std.mem.Allocator, events: []Event) void {
    allocator.free(events);
}

pub fn freeResult(allocator: std.mem.Allocator, result: ApplyResult) void {
    allocator.free(result.events);
    allocator.free(result.effects);
}

fn sampleCatalog() Catalog {
    const skills = struct {
        const ada = [_]character.SkillDef{
            .{ .name = "spot", .value = 40 },
        };
    };
    return .{
        .characters = &.{
            .{
                .id = "ada",
                .name = "Ada",
                .race = "human",
                .tier = 1,
                .attributes = .{ 50, 50, 50, 50, 50, 50 },
                .max_hp = 8,
                .max_san = 8,
                .max_luck = 5,
                .skills = &skills.ada,
            },
        },
        .effects = &.{
            .{
                .id = "guard",
                .source = .item,
                .modifier = .{ .check_delta = 5 },
                .duration = 1,
            },
        },
        .items = &.{
            .{ .id = "charm", .max_durability = 1, .effect_id = "guard", .consumable = true },
        },
    };
}

const test_clock = Clock{ .now_ms = 1_000 };

fn commit(game: *Game, command: Command) Error!ApplyResult {
    return game.transact(command, test_clock, &game.rng);
}

fn commitAll(game: *Game, commands: []const Command) Error!void {
    for (commands) |command| {
        freeResult(game.allocator, try commit(game, command));
    }
}

test "phase machine walks the round lifecycle" {
    const allocator = std.testing.allocator;
    var game = Game.init(allocator, sampleCatalog(), 1);
    defer game.deinit();

    const created = try commit(&game, .begin_character_creation);
    defer freeResult(allocator, created);
    try std.testing.expectEqual(Phase.character_creation, game.phase);

    freeResult(allocator, try commit(&game, .{ .add_character = "ada" }));
    freeResult(allocator, try commit(&game, .begin_prologue));
    const collect = try commit(&game, .begin_action_collection);
    defer freeResult(allocator, collect);
    try std.testing.expectEqual(@as(usize, 1), collect.effects.len);
    try std.testing.expect(collect.effects[0] == .arm_timer);
    try std.testing.expectEqual(@as(u64, 1_000 + action_timeout_ms), collect.effects[0].arm_timer.fire_at_ms);

    freeResult(allocator, try commit(&game, .{ .submit_action = .{ .actor_id = "ada", .text = "search the desk" } }));
    freeResult(allocator, try commit(&game, .{ .declare_crisis = "ambush" }));
    freeResult(allocator, try commit(&game, .begin_resolution));

    const checked = try commit(&game, .{ .resolve_check = .{ .actor_id = "ada", .target = 50 } });
    defer freeResult(allocator, checked);
    try std.testing.expect(checked.events[0].body == .check_resolved);
    try std.testing.expectEqual(test_clock.now_ms, checked.events[0].at_ms);
    try std.testing.expect(checked.events[0].body.check_resolved.result.roll_count >= 1);

    freeResult(allocator, try commit(&game, .finish_resolution));
    try std.testing.expectEqual(Phase.narration, game.phase);

    freeResult(allocator, try commit(&game, .finish_narration));
    try std.testing.expectEqual(Phase.action_collection, game.phase);
}

test "action length and phase errors" {
    const allocator = std.testing.allocator;
    var game = Game.init(allocator, sampleCatalog(), 3);
    defer game.deinit();

    try std.testing.expectError(error.WrongPhase, commit(&game, .begin_prologue));
    try commitAll(&game, &.{
        .begin_character_creation,
        .{ .add_character = "ada" },
        .begin_prologue,
        .begin_action_collection,
    });

    try std.testing.expectError(error.EmptyAction, commit(&game, .{ .submit_action = .{ .actor_id = "ada", .text = "" } }));
    const too_long = "xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx";
    try std.testing.expectEqual(@as(usize, 81), too_long.len);
    try std.testing.expectError(error.ActionTooLong, commit(&game, .{ .submit_action = .{
        .actor_id = "ada",
        .text = too_long,
    } }));
}

test "crisis must be declared before resolution" {
    const allocator = std.testing.allocator;
    var game = Game.init(allocator, sampleCatalog(), 4);
    defer game.deinit();
    try commitAll(&game, &.{
        .begin_character_creation,
        .{ .add_character = "ada" },
        .begin_prologue,
        .begin_action_collection,
    });

    game.crises[0] = .{ .id = "flood", .declared = false };
    game.crisis_len = 1;
    try std.testing.expectError(error.CrisisNotDeclared, commit(&game, .begin_resolution));

    freeResult(allocator, try commit(&game, .{ .declare_crisis = "flood" }));
    freeResult(allocator, try commit(&game, .begin_resolution));
    try std.testing.expectEqual(Phase.resolution, game.phase);
}

test "timeout wins over a late action" {
    const allocator = std.testing.allocator;
    var game = Game.init(allocator, sampleCatalog(), 8);
    defer game.deinit();
    try commitAll(&game, &.{
        .begin_character_creation,
        .{ .add_character = "ada" },
        .begin_prologue,
        .begin_action_collection,
    });
    const timed = try commit(&game, .{ .timer_fired = .{
        .timer_id = game.turn_timer_id,
        .generation = game.turn_timer_generation,
    } });
    defer freeResult(allocator, timed);
    try std.testing.expect(game.collection_closed);
    try std.testing.expectError(error.CollectionClosed, commit(&game, .{ .submit_action = .{
        .actor_id = "ada",
        .text = "late",
    } }));
    try std.testing.expectEqual(@as(u8, 0), game.action_len);
}

test "dying rescue and item use" {
    const allocator = std.testing.allocator;
    var game = Game.init(allocator, sampleCatalog(), 99);
    defer game.deinit();
    try commitAll(&game, &.{
        .begin_character_creation,
        .{ .add_character = "ada" },
        .begin_prologue,
        .begin_action_collection,
        .begin_resolution,
    });

    const hurt = try commit(&game, .{ .harm = .{ .actor_id = "ada", .hp = 8, .san = 8 } });
    defer freeResult(allocator, hurt);
    try std.testing.expect(game.actors[0].dying.active);

    freeResult(allocator, try commit(&game, .{ .rescue = .{ .actor_id = "ada", .hp = 2, .san = 2 } }));
    try std.testing.expect(!game.actors[0].dying.active);

    try item.add(&game.actors[0].bag, game.catalog.items, "charm", 1);
    const used = try commit(&game, .{ .use_item = .{ .actor_id = "ada", .item_id = "charm" } });
    defer freeResult(allocator, used);
    try std.testing.expect(used.events[0].body == .item_used);
}

test "same seed produces the same check sequence" {
    const allocator = std.testing.allocator;
    var left = Game.init(allocator, sampleCatalog(), 123);
    defer left.deinit();
    var right = Game.init(allocator, sampleCatalog(), 123);
    defer right.deinit();
    const setup = [_]Command{
        .begin_character_creation,
        .{ .add_character = "ada" },
        .begin_prologue,
        .begin_action_collection,
        .begin_resolution,
    };
    try commitAll(&left, &setup);
    try commitAll(&right, &setup);
    const a = try commit(&left, .{ .resolve_check = .{ .actor_id = "ada", .target = 60, .disadvantage = true } });
    defer freeResult(allocator, a);
    const b = try commit(&right, .{ .resolve_check = .{ .actor_id = "ada", .target = 60, .disadvantage = true } });
    defer freeResult(allocator, b);
    try std.testing.expectEqual(a.events[0].body.check_resolved.result.kept, b.events[0].body.check_resolved.result.kept);
}

test "tasks update in place" {
    const allocator = std.testing.allocator;
    var game = Game.init(allocator, sampleCatalog(), 5);
    defer game.deinit();
    freeResult(allocator, try commit(&game, .begin_character_creation));
    freeResult(allocator, try commit(&game, .{ .set_task = .{ .id = "find-key", .status = .active } }));
    freeResult(allocator, try commit(&game, .{ .set_task = .{ .id = "find-key", .status = .complete } }));
    try std.testing.expectEqual(TaskStatus.complete, game.tasks[0].status);
    try std.testing.expectEqual(@as(u8, 1), game.task_len);
}

test "restored prng state continues the same draws" {
    const allocator = std.testing.allocator;
    var game = Game.init(allocator, sampleCatalog(), 77);
    defer game.deinit();
    try commitAll(&game, &.{
        .begin_character_creation,
        .{ .add_character = "ada" },
        .begin_prologue,
        .begin_action_collection,
        .begin_resolution,
    });
    const snap = game.rngState();
    const first = try commit(&game, .{ .resolve_check = .{ .actor_id = "ada", .target = 50 } });
    defer freeResult(allocator, first);
    game.restoreRng(snap);
    const replayed = try commit(&game, .{ .resolve_check = .{ .actor_id = "ada", .target = 50 } });
    defer freeResult(allocator, replayed);
    try std.testing.expectEqual(first.events[0].body.check_resolved.result.kept, replayed.events[0].body.check_resolved.result.kept);
}

test "decide does not mutate state and replay does not reroll" {
    const allocator = std.testing.allocator;
    var game = Game.init(allocator, sampleCatalog(), 55);
    defer game.deinit();
    try commitAll(&game, &.{
        .begin_character_creation,
        .{ .add_character = "ada" },
        .begin_prologue,
        .begin_action_collection,
        .begin_resolution,
    });

    const before_hp = game.actors[0].hp;
    var preview_rng = game.rng;
    const decision = try game.decide(.{ .harm = .{ .actor_id = "ada", .hp = 3 } }, test_clock, &preview_rng);
    defer freeResult(allocator, decision);
    try std.testing.expectEqual(before_hp, game.actors[0].hp);
    try std.testing.expectEqual(@as(i16, 5), decision.events[0].body.harm_applied.hp);

    try game.applyEvents(decision.events);
    try std.testing.expectEqual(@as(i16, 5), game.actors[0].hp);

    var replayed = Game.init(allocator, sampleCatalog(), 55);
    defer replayed.deinit();
    try commitAll(&replayed, &.{
        .begin_character_creation,
        .{ .add_character = "ada" },
        .begin_prologue,
        .begin_action_collection,
        .begin_resolution,
    });
    const harm_decision = try game.decide(.{ .harm = .{ .actor_id = "ada", .hp = 2 } }, test_clock, &game.rng);
    defer freeResult(allocator, harm_decision);
    try game.applyEvents(harm_decision.events);
    const check_decision = try game.decide(.{ .resolve_check = .{
        .actor_id = "ada",
        .target = 40,
        .advantage = true,
    } }, test_clock, &game.rng);
    defer freeResult(allocator, check_decision);
    try game.applyEvents(check_decision.events);

    const rng_before = replayed.rngState();
    try replayed.replay(harm_decision.events);
    try replayed.replay(check_decision.events);
    try std.testing.expectEqual(game.actors[0].hp, replayed.actors[0].hp);
    try std.testing.expectEqual(game.phase, replayed.phase);
    try std.testing.expectEqual(rng_before.s, replayed.rngState().s);
    try std.testing.expect(!std.mem.eql(u64, &game.rngState().s, &replayed.rngState().s));
}

test "roll_dice records the expression and result through decide and apply" {
    const allocator = std.testing.allocator;
    var game = Game.init(allocator, sampleCatalog(), 17);
    defer game.deinit();
    freeResult(allocator, try commit(&game, .begin_character_creation));

    const before_rng = game.rngState();
    var preview_rng = game.rng;
    const decision = try game.decide(.{ .roll_dice = "1d20" }, test_clock, &preview_rng);
    defer freeResult(allocator, decision);
    try std.testing.expectEqualStrings("", game.last_roll_expr);
    try std.testing.expect(game.last_roll == null);
    try std.testing.expectEqual(before_rng.s, game.rngState().s);
    try std.testing.expect(decision.events[0].body == .dice_rolled);
    try std.testing.expectEqualStrings("1d20", decision.events[0].body.dice_rolled.expr);
    const recorded = decision.events[0].body.dice_rolled.result;
    try std.testing.expect(recorded.total >= 1 and recorded.total <= 20);
    try std.testing.expectEqual(@as(u8, 1), recorded.group_count);
    try std.testing.expectEqual(recorded.groups[0].faces[0].value, @as(u16, @intCast(recorded.total)));

    try game.applyEvents(decision.events);
    game.rng = preview_rng;
    try std.testing.expectEqualStrings("1d20", game.last_roll_expr);
    try std.testing.expectEqual(recorded.total, game.last_roll.?.total);
    try std.testing.expectEqual(preview_rng.save().s, game.rngState().s);
}

test "roll_dice rejects trailing garbage and changes nothing" {
    const allocator = std.testing.allocator;
    var game = Game.init(allocator, sampleCatalog(), 19);
    defer game.deinit();
    freeResult(allocator, try commit(&game, .begin_character_creation));

    const before_rng = game.rngState();
    const before_phase = game.phase;
    try std.testing.expectError(error.TrailingInput, game.decide(.{ .roll_dice = "1d20xyz" }, test_clock, &game.rng));
    try std.testing.expectEqual(before_phase, game.phase);
    try std.testing.expectEqualStrings("", game.last_roll_expr);
    try std.testing.expect(game.last_roll == null);
    try std.testing.expectEqual(before_rng.s, game.rngState().s);
}

test "roll_dice replay applies the recorded event without rerolling" {
    const allocator = std.testing.allocator;
    var game = Game.init(allocator, sampleCatalog(), 23);
    defer game.deinit();
    freeResult(allocator, try commit(&game, .begin_character_creation));

    const rolled = try commit(&game, .{ .roll_dice = "2d6+3" });
    defer freeResult(allocator, rolled);
    try std.testing.expect(rolled.events[0].body == .dice_rolled);
    const committed_total = rolled.events[0].body.dice_rolled.result.total;
    const committed_rng = game.rngState();

    var replayed = Game.init(allocator, sampleCatalog(), 23);
    defer replayed.deinit();
    freeResult(allocator, try commit(&replayed, .begin_character_creation));
    const rng_before_replay = replayed.rngState();
    try std.testing.expect(!std.mem.eql(u64, &committed_rng.s, &rng_before_replay.s));

    try replayed.replay(rolled.events);
    try std.testing.expectEqualStrings("2d6+3", replayed.last_roll_expr);
    try std.testing.expectEqual(committed_total, replayed.last_roll.?.total);
    try std.testing.expectEqual(committed_rng.s, replayed.rngState().s);
    try std.testing.expectEqual(
        rolled.events[0].body.dice_rolled.result.groups[0].faces[0].value,
        replayed.last_roll.?.groups[0].faces[0].value,
    );
}

test "tool state proposals commit only through decide and apply" {
    const allocator = std.testing.allocator;
    var game = Game.init(allocator, sampleCatalog(), 9);
    defer game.deinit();
    freeResult(allocator, try commit(&game, .begin_character_creation));

    var preview_rng = game.rng;
    const decision = try game.decide(.{ .propose_tool_state = .{
        .name = "inventory",
        .payload = "grant:lantern",
    } }, test_clock, &preview_rng);
    defer freeResult(allocator, decision);
    try std.testing.expectEqualStrings("", game.last_tool_name);
    try std.testing.expect(decision.events[0].body == .tool_state_committed);

    try game.applyEvents(decision.events);
    try std.testing.expectEqualStrings("inventory", game.last_tool_name);
    try std.testing.expectEqualStrings("grant:lantern", game.last_tool_payload);
    try std.testing.expectError(error.InvalidToolProposal, game.decide(.{ .propose_tool_state = .{
        .name = "",
        .payload = "x",
    } }, test_clock, &preview_rng));
}

test "round commit records a history checkpoint" {
    const allocator = std.testing.allocator;
    var game = Game.init(allocator, sampleCatalog(), 11);
    defer game.deinit();
    try commitAll(&game, &.{
        .begin_character_creation,
        .{ .add_character = "ada" },
        .begin_prologue,
        .begin_action_collection,
        .begin_resolution,
        .finish_resolution,
    });
    try std.testing.expect(game.history.nodeCount() >= 1);
    const node = try game.history.get(game.history.head_id.?);
    try std.testing.expect(node.checkpoint);
    var child = try game.forkFromCheckpoint(node.id, "ada", true);
    defer child.deinit();
    try std.testing.expect(game.paused);
    try std.testing.expect(game.history.paused);
    try std.testing.expect(!child.paused);
    try std.testing.expect(!child.history.paused);
}

test "checkpoint fork continues independently while the original stays paused" {
    const allocator = std.testing.allocator;
    var original = Game.init(allocator, sampleCatalog(), 21);
    defer original.deinit();
    try commitAll(&original, &.{
        .begin_character_creation,
        .{ .add_character = "ada" },
        .begin_prologue,
        .begin_action_collection,
        .begin_resolution,
        .finish_resolution,
    });
    const checkpoint = original.history.head_id.?;
    const original_hp = original.actors[0].hp;

    var forked = try original.forkFromCheckpoint(checkpoint, "ada", true);
    defer forked.deinit();

    try std.testing.expect(original.paused);
    try std.testing.expectError(error.GamePaused, commit(&original, .finish_narration));
    try std.testing.expectEqual(original_hp, original.actors[0].hp);

    freeResult(allocator, try commit(&forked, .finish_narration));
    freeResult(allocator, try commit(&forked, .begin_resolution));
    freeResult(allocator, try commit(&forked, .{ .harm = .{ .actor_id = "ada", .hp = 2 } }));
    try std.testing.expectEqual(original_hp - 2, forked.actors[0].hp);
    try std.testing.expectEqual(original_hp, original.actors[0].hp);
    try std.testing.expect(forked.history.nodeCount() >= original.history.nodeCount());
}

test "forking an earlier checkpoint restores that checkpoint state" {
    const allocator = std.testing.allocator;
    var original = Game.init(allocator, sampleCatalog(), 31);
    defer original.deinit();
    try commitAll(&original, &.{
        .begin_character_creation,
        .{ .add_character = "ada" },
        .begin_prologue,
        .begin_action_collection,
        .begin_resolution,
        .finish_resolution,
    });
    const checkpoint = original.history.head_id.?;
    const checkpoint_hp = original.actors[0].hp;
    const checkpoint_phase = original.phase;

    freeResult(allocator, try commit(&original, .finish_narration));
    freeResult(allocator, try commit(&original, .begin_resolution));
    freeResult(allocator, try commit(&original, .{ .harm = .{ .actor_id = "ada", .hp = 3 } }));
    try std.testing.expect(original.actors[0].hp != checkpoint_hp);
    try std.testing.expect(original.phase != checkpoint_phase);

    var child = try original.forkFromCheckpoint(checkpoint, "ada", true);
    defer child.deinit();
    try std.testing.expect(original.paused);
    try std.testing.expectEqual(checkpoint_hp, child.actors[0].hp);
    try std.testing.expectEqual(checkpoint_phase, child.phase);
    try std.testing.expectEqual(original.actors[0].hp, checkpoint_hp - 3);
}

test "group checkpoint fork requires the host and confirmation" {
    const allocator = std.testing.allocator;
    var game = Game.init(allocator, sampleCatalog(), 41);
    defer game.deinit();
    try game.bindHost(true, "host");
    try commitAll(&game, &.{
        .begin_character_creation,
        .{ .add_character = "ada" },
        .begin_prologue,
        .begin_action_collection,
        .begin_resolution,
        .finish_resolution,
    });
    const checkpoint = game.history.head_id.?;

    try std.testing.expectError(error.ConfirmationRequired, game.forkFromCheckpoint(checkpoint, "host", false));
    try std.testing.expectError(error.HostRequired, game.forkFromCheckpoint(checkpoint, "ada", true));
    try std.testing.expect(!game.paused);

    var child = try game.forkFromCheckpoint(checkpoint, "host", true);
    defer child.deinit();
    try std.testing.expect(game.paused);
    try std.testing.expect(!child.paused);
    try std.testing.expect(child.is_group);
    try std.testing.expectEqualStrings("host", child.host_id);
}

test "scenario action and timeout overrides reach the engine" {
    const allocator = std.testing.allocator;
    var catalog = sampleCatalog();
    catalog.action_limit = 8;
    catalog.timeout_ms = 5_000;
    var game = Game.init(allocator, catalog, 42);
    defer game.deinit();
    try commitAll(&game, &.{
        .begin_character_creation,
        .{ .add_character = "ada" },
        .begin_prologue,
    });
    const collect = try commit(&game, .begin_action_collection);
    defer freeResult(allocator, collect);
    try std.testing.expectEqual(@as(u64, 1_000 + 5_000), collect.effects[0].arm_timer.fire_at_ms);

    try std.testing.expectError(error.ActionTooLong, commit(&game, .{ .submit_action = .{
        .actor_id = "ada",
        .text = "123456789",
    } }));
    freeResult(allocator, try commit(&game, .{ .submit_action = .{
        .actor_id = "ada",
        .text = "12345678",
    } }));
    try std.testing.expectEqual(@as(u8, 1), game.action_len);
}
