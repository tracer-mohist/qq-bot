//! Character definitions and runtime instances.
//!
//! Race is descriptive text. Tier is independent of race. Base attributes
//! live on the immutable definition. Runtime code computes temporary
//! modifiers from effects instead of rewriting those bases.

const std = @import("std");
const effect = @import("effect.zig");
const item = @import("item.zig");

pub const max_name_len: u8 = 64;
pub const max_race_len: u8 = 64;
pub const max_skills: u8 = 32;
pub const max_skill_name_len: u8 = 32;

pub const Attr = effect.Attr;

pub const SkillDef = struct {
    name: []const u8,
    value: u8,
};

pub const Definition = struct {
    id: []const u8,
    name: []const u8,
    race: []const u8,
    tier: u8,
    attributes: [effect.attr_count]u8,
    max_hp: i16,
    max_san: i16,
    max_luck: i16,
    skills: []const SkillDef = &.{},
};

pub const SkillState = struct {
    name_index: u8,
    value: u8,
};

pub const Dying = struct {
    active: bool = false,
    hp_zero: bool = false,
    san_zero: bool = false,
    rounds_left: u8 = 0,
};

pub const Instance = struct {
    def_index: u8,
    hp: i16,
    san: i16,
    exp: i32 = 0,
    luck: i16,
    skills: [max_skills]SkillState = undefined,
    skill_len: u8 = 0,
    effects: effect.Board = .{},
    bag: item.Bag = .{},
    dying: Dying = .{},
    dead: bool = false,

    pub fn skillSlice(self: *const Instance) []const SkillState {
        return self.skills[0..self.skill_len];
    }
};

pub const Error = error{
    InvalidName,
    InvalidRace,
    InvalidAttribute,
    InvalidResource,
    UnknownSkill,
    SkillCapacity,
    InsufficientLuck,
    InsufficientExp,
    Dead,
};

pub fn validateDef(def: Definition) Error!void {
    if (def.id.len == 0 or def.id.len > max_name_len) return error.InvalidName;
    if (def.name.len == 0 or def.name.len > max_name_len) return error.InvalidName;
    if (def.race.len == 0 or def.race.len > max_race_len) return error.InvalidRace;
    if (def.max_hp <= 0 or def.max_san <= 0 or def.max_luck < 0) return error.InvalidResource;
    for (def.attributes) |score| {
        if (score == 0) return error.InvalidAttribute;
    }
    if (def.skills.len > max_skills) return error.SkillCapacity;
    for (def.skills) |skill| {
        if (skill.name.len == 0 or skill.name.len > max_skill_name_len) return error.InvalidName;
        if (skill.value == 0) return error.InvalidAttribute;
    }
}

pub fn instantiate(def_index: u8, def: Definition) Error!Instance {
    try validateDef(def);
    var inst = Instance{
        .def_index = def_index,
        .hp = def.max_hp,
        .san = def.max_san,
        .luck = def.max_luck,
    };
    for (def.skills, 0..) |skill, index| {
        inst.skills[index] = .{ .name_index = @intCast(index), .value = skill.value };
        inst.skill_len += 1;
    }
    return inst;
}

pub fn findSkill(def: Definition, name: []const u8) ?u8 {
    for (def.skills, 0..) |skill, index| {
        if (std.mem.eql(u8, skill.name, name)) return @intCast(index);
    }
    return null;
}

pub fn baseAttr(def: Definition, attr: Attr) u8 {
    return def.attributes[@backingInt(attr)];
}

pub fn effectiveAttr(def: Definition, inst: Instance, defs: []const effect.Definition, attr: Attr) i16 {
    const base: i16 = baseAttr(def, attr);
    return base + effect.attrBonus(inst.effects, defs, attr);
}

pub fn skillValue(inst: Instance, skill_index: u8) Error!u8 {
    if (skill_index >= inst.skill_len) return error.UnknownSkill;
    return inst.skills[skill_index].value;
}

pub fn setSkill(inst: *Instance, skill_index: u8, value: u8) Error!void {
    if (skill_index >= inst.skill_len) return error.UnknownSkill;
    if (value == 0) return error.InvalidAttribute;
    inst.skills[skill_index].value = value;
}

pub const Damage = struct {
    hp: i16 = 0,
    san: i16 = 0,
};

pub const HarmResult = struct {
    hp: i16,
    san: i16,
    entered_dying: bool,
    died: bool,
};

/// Apply HP and SAN loss together so simultaneous zeros share one dying window.
pub fn applyHarm(def: Definition, inst: *Instance, loss: Damage) Error!HarmResult {
    if (inst.dead) return error.Dead;
    if (loss.hp < 0 or loss.san < 0) return error.InvalidResource;
    inst.hp = clampPool(inst.hp - loss.hp, def.max_hp);
    inst.san = clampPool(inst.san - loss.san, def.max_san);
    return refreshDying(inst);
}

pub fn heal(def: Definition, inst: *Instance, gain: Damage) Error!HarmResult {
    if (inst.dead) return error.Dead;
    if (gain.hp < 0 or gain.san < 0) return error.InvalidResource;
    inst.hp = clampPool(inst.hp + gain.hp, def.max_hp);
    inst.san = clampPool(inst.san + gain.san, def.max_san);
    return refreshDying(inst);
}

pub fn spendLuck(inst: *Instance, amount: i16) Error!void {
    if (amount <= 0) return error.InvalidResource;
    if (inst.luck < amount) return error.InsufficientLuck;
    inst.luck -= amount;
}

pub fn restoreLuck(def: Definition, inst: *Instance, amount: i16) Error!void {
    if (amount <= 0) return error.InvalidResource;
    inst.luck = @min(def.max_luck, inst.luck + amount);
}

pub fn gainExp(inst: *Instance, amount: i32) Error!void {
    if (amount < 0) return error.InvalidResource;
    inst.exp = std.math.add(i32, inst.exp, amount) catch return error.InvalidResource;
}

pub fn spendExp(inst: *Instance, amount: i32) Error!void {
    if (amount < 0) return error.InvalidResource;
    if (inst.exp < amount) return error.InsufficientExp;
    inst.exp -= amount;
}

pub fn tickDying(inst: *Instance) bool {
    if (!inst.dying.active or inst.dead) return inst.dead;
    if (inst.dying.rounds_left > 0) inst.dying.rounds_left -= 1;
    if (inst.dying.rounds_left == 0 and (inst.hp <= 0 or inst.san <= 0)) {
        inst.dead = true;
        inst.dying.active = false;
        return true;
    }
    return false;
}

fn refreshDying(inst: *Instance) HarmResult {
    const hp_zero = inst.hp <= 0;
    const san_zero = inst.san <= 0;
    var entered = false;
    if ((hp_zero or san_zero) and !inst.dying.active and !inst.dead) {
        inst.dying = .{
            .active = true,
            .hp_zero = hp_zero,
            .san_zero = san_zero,
            .rounds_left = 1,
        };
        entered = true;
    } else if (inst.dying.active) {
        inst.dying.hp_zero = hp_zero;
        inst.dying.san_zero = san_zero;
        if (!hp_zero and !san_zero) {
            inst.dying = .{};
        }
    }
    return .{
        .hp = inst.hp,
        .san = inst.san,
        .entered_dying = entered,
        .died = inst.dead,
    };
}

fn clampPool(value: i16, max: i16) i16 {
    if (value < 0) return 0;
    if (value > max) return max;
    return value;
}

fn sampleDef() Definition {
    return .{
        .id = "ada",
        .name = "Ada",
        .race = "human wanderer",
        .tier = 2,
        .attributes = .{ 50, 55, 45, 60, 40, 35 },
        .max_hp = 10,
        .max_san = 10,
        .max_luck = 8,
        .skills = &.{
            .{ .name = "spot", .value = 40 },
            .{ .name = "persuade", .value = 35 },
        },
    };
}

test "race is text and tier stays independent" {
    const def = sampleDef();
    try validateDef(def);
    try std.testing.expectEqualStrings("human wanderer", def.race);
    try std.testing.expectEqual(@as(u8, 2), def.tier);
}

test "effective attributes add temporary modifiers only" {
    const def = sampleDef();
    var inst = try instantiate(0, def);
    const effect_defs = [_]effect.Definition{
        .{
            .id = "focus",
            .source = .skill,
            .modifier = .{ .attr = .intelligence, .attr_delta = 8 },
            .duration = 1,
        },
    };
    try effect.apply(&inst.effects, &effect_defs, "focus");
    try std.testing.expectEqual(@as(u8, 60), baseAttr(def, .intelligence));
    try std.testing.expectEqual(@as(i16, 68), effectiveAttr(def, inst, &effect_defs, .intelligence));
}

test "simultaneous hp and san loss opens one dying window" {
    const def = sampleDef();
    var inst = try instantiate(0, def);
    const hurt = try applyHarm(def, &inst, .{ .hp = 10, .san = 10 });
    try std.testing.expect(hurt.entered_dying);
    try std.testing.expect(inst.dying.active);
    try std.testing.expect(inst.dying.hp_zero and inst.dying.san_zero);
    try std.testing.expectEqual(@as(u8, 1), inst.dying.rounds_left);

    const partial = try heal(def, &inst, .{ .hp = 3 });
    try std.testing.expect(!partial.died);
    try std.testing.expect(inst.dying.active);

    _ = try heal(def, &inst, .{ .san = 2 });
    try std.testing.expect(!inst.dying.active);
}

test "dying expires after one rescue round" {
    const def = sampleDef();
    var inst = try instantiate(0, def);
    _ = try applyHarm(def, &inst, .{ .hp = 10 });
    try std.testing.expect(tickDying(&inst));
    try std.testing.expect(inst.dead);
}

test "luck and exp ledger rejects overdrafts" {
    const def = sampleDef();
    var inst = try instantiate(0, def);
    try spendLuck(&inst, 3);
    try std.testing.expectEqual(@as(i16, 5), inst.luck);
    try std.testing.expectError(error.InsufficientLuck, spendLuck(&inst, 6));
    try gainExp(&inst, 12);
    try spendExp(&inst, 2);
    try std.testing.expectEqual(@as(i32, 10), inst.exp);
    try std.testing.expectError(error.InsufficientExp, spendExp(&inst, 11));
}
