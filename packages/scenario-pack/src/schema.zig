//! Local schema stand-ins for `packages/trpg-core` and `packages/narrative-engine`.
//!
//! Those packages are not on this branch. After they land, replace these types
//! with imports from the owning packages and add the recorded DAG edges.
//! `trpg-core` remains the authority for dice evaluation, checks, effects,
//! tasks, crises, and turn state. `narrative-engine` remains the authority for
//! GM/NPC context, visibility filtering, and biography export.
//!
//! This file is the scenario-pack data contract until that reconciliation.
//! History-tree nodes, checkpoints, and forks belong to `trpg-core`.
//! After `trpg-core` lands, the allowed edge is `scenario-pack` → `trpg-core`.

/// QQ play surface. C2C and Group sessions stay isolated.
pub const PlayMode = enum {
    c2c,
    group,
};

/// Lore visibility. `player` and `gm` entries stay out of group messages.
pub const Visibility = enum {
    public,
    player,
    gm,
};

pub const Advantage = enum {
    none,
    advantage,
    disadvantage,
};

pub const EndingKind = enum {
    success,
    failure,
    mixed,
};

/// Unified d100 check declaration. Evaluation belongs to `trpg-core`.
pub const CheckRule = struct {
    die: []const u8,
    success: enum { lte_target } = .lte_target,
    advantage_keep: enum { lower } = .lower,
    disadvantage_keep: enum { higher } = .higher,
};

pub const GrowthRule = struct {
    die: []const u8,
    success: enum { gt_current } = .gt_current,
};

pub const PressureRule = struct {
    resource_id: []const u8,
    per_round: u8,
};

pub const AttributeDef = struct {
    id: []const u8,
    name: []const u8,
    min: u8,
    max: u8,
};

pub const ResourceDef = struct {
    id: []const u8,
    name: []const u8,
    min: i16,
    max: i16,
};

pub const ConditionDef = struct {
    id: []const u8,
    name: []const u8,
};

/// Immutable effect definition. Runtime modifiers belong to `trpg-core`.
pub const EffectDef = struct {
    id: []const u8,
    name: []const u8,
    resource_id: []const u8,
    delta: i16,
};

pub const Rulebook = struct {
    id: []const u8,
    title: []const u8,
    check: CheckRule,
    growth: GrowthRule,
    pressure: PressureRule,
    attributes: []const AttributeDef,
    resources: []const ResourceDef,
    conditions: []const ConditionDef,
    dying_rounds: u8,
};

pub const LoreEntry = struct {
    id: []const u8,
    title: []const u8,
    body: []const u8,
    tags: []const []const u8,
    visibility: Visibility,
};

pub const NpcDef = struct {
    id: []const u8,
    name: []const u8,
    /// Descriptive text. Independent of `tier`.
    race: []const u8,
    tier: u8,
    public_bio: []const u8,
    hidden_notes: []const u8,
};

pub const ItemDef = struct {
    id: []const u8,
    name: []const u8,
    durability: u8,
    effect_ids: []const []const u8,
};

pub const World = struct {
    id: []const u8,
    title: []const u8,
    lore: []const LoreEntry,
    npcs: []const NpcDef,
    items: []const ItemDef,
    effects: []const EffectDef,
};

pub const CheckDef = struct {
    id: []const u8,
    attribute_id: []const u8,
    advantage: Advantage = .none,
};

pub const TaskDef = struct {
    id: []const u8,
    title: []const u8,
    summary: []const u8,
};

pub const CrisisDef = struct {
    id: []const u8,
    title: []const u8,
    /// Scene that must declare this crisis before resolution.
    declared_in: []const u8,
};

pub const Exit = struct {
    action: []const u8,
    to: []const u8,
    requires_check: ?[]const u8 = null,
    requires_item: ?[]const u8 = null,
    sets_task: ?[]const u8 = null,
    declares_crisis: ?[]const u8 = null,
};

pub const Scene = struct {
    id: []const u8,
    title: []const u8,
    body: []const u8,
    gm_notes: []const u8,
    npc_ids: []const []const u8,
    item_ids: []const []const u8,
    lore_ids: []const []const u8,
    exits: []const Exit,
    ending_id: ?[]const u8 = null,
};

pub const Ending = struct {
    id: []const u8,
    title: []const u8,
    body: []const u8,
    kind: EndingKind,
};

pub const FallbackLine = struct {
    id: []const u8,
    text: []const u8,
};

pub const Scenario = struct {
    id: []const u8,
    world_id: []const u8,
    rulebook_id: []const u8,
    mode: PlayMode,
    min_players: u8,
    max_players: u8,
    title: []const u8,
    summary: []const u8,
    prologue: []const u8,
    start_scene: []const u8,
    action_limit_chars: u8,
    collect_timeout_s: u16,
    scenes: []const Scene,
    checks: []const CheckDef,
    tasks: []const TaskDef,
    crises: []const CrisisDef,
    endings: []const Ending,
    fallback_narration: []const FallbackLine,
};
