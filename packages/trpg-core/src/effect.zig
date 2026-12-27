//! Unified effect definitions shared by talents, skills, items, and conditions.
//!
//! Definitions are immutable. Runtime instances carry remaining duration and
//! stacks. Temporary modifiers are summed from active instances; base stats
//! stay unchanged.

const std = @import("std");

pub const max_effects: u8 = 32;
pub const max_id_len: u8 = 32;

pub const Source = enum {
    talent,
    skill,
    item,
    condition,
    crisis,
};

pub const Attr = enum(u8) {
    strength = 0,
    dexterity = 1,
    constitution = 2,
    intelligence = 3,
    wisdom = 4,
    charisma = 5,
};

pub const attr_count: usize = 6;

pub const Modifier = struct {
    attr: ?Attr = null,
    attr_delta: i16 = 0,
    check_delta: i16 = 0,
    hp_delta: i16 = 0,
    san_delta: i16 = 0,
    periodic_hp: i16 = 0,
    periodic_san: i16 = 0,
};

pub const StackPolicy = enum {
    refresh,
    stack,
    replace,
};

pub const Definition = struct {
    id: []const u8,
    source: Source,
    modifier: Modifier = .{},
    duration: u16 = 0,
    max_stacks: u8 = 1,
    stack_policy: StackPolicy = .refresh,
};

pub const Instance = struct {
    def_index: u8,
    remaining: u16,
    stacks: u8,
};

pub const Board = struct {
    items: [max_effects]Instance = undefined,
    len: u8 = 0,

    pub fn slice(self: *const Board) []const Instance {
        return self.items[0..self.len];
    }
};

pub const ApplyError = error{
    UnknownEffect,
    EffectCapacity,
    InvalidId,
};

pub const TickResult = struct {
    hp_delta: i16 = 0,
    san_delta: i16 = 0,
    expired: u8 = 0,
};

pub fn findDef(defs: []const Definition, id: []const u8) ?u8 {
    for (defs, 0..) |def, index| {
        if (std.mem.eql(u8, def.id, id)) return @intCast(index);
    }
    return null;
}

pub fn apply(board: *Board, defs: []const Definition, id: []const u8) ApplyError!void {
    if (id.len == 0 or id.len > max_id_len) return error.InvalidId;
    const def_index = findDef(defs, id) orelse return error.UnknownEffect;
    const def = defs[def_index];

    var i: u8 = 0;
    while (i < board.len) : (i += 1) {
        if (board.items[i].def_index != def_index) continue;
        switch (def.stack_policy) {
            .refresh => {
                board.items[i].remaining = def.duration;
            },
            .replace => {
                board.items[i].remaining = def.duration;
                board.items[i].stacks = 1;
            },
            .stack => {
                if (board.items[i].stacks < def.max_stacks) board.items[i].stacks += 1;
                board.items[i].remaining = def.duration;
            },
        }
        return;
    }

    if (board.len >= max_effects) return error.EffectCapacity;
    board.items[board.len] = .{
        .def_index = def_index,
        .remaining = def.duration,
        .stacks = 1,
    };
    board.len += 1;
}

pub fn remove(board: *Board, def_index: u8) bool {
    var i: u8 = 0;
    while (i < board.len) : (i += 1) {
        if (board.items[i].def_index != def_index) continue;
        board.items[i] = board.items[board.len - 1];
        board.len -= 1;
        return true;
    }
    return false;
}

pub fn attrBonus(board: Board, defs: []const Definition, attr: Attr) i16 {
    var total: i16 = 0;
    for (board.slice()) |inst| {
        const def = defs[inst.def_index];
        if (def.modifier.attr) |target| {
            if (target == attr) total += def.modifier.attr_delta * inst.stacks;
        }
    }
    return total;
}

pub fn checkBonus(board: Board, defs: []const Definition) i16 {
    var total: i16 = 0;
    for (board.slice()) |inst| {
        const def = defs[inst.def_index];
        total += def.modifier.check_delta * inst.stacks;
    }
    return total;
}

/// Advance durations by one tick. Duration 0 means permanent until removed.
pub fn tick(board: *Board, defs: []const Definition) TickResult {
    var result = TickResult{};
    var i: u8 = 0;
    while (i < board.len) {
        const inst = board.items[i];
        const def = defs[inst.def_index];
        result.hp_delta += def.modifier.periodic_hp * inst.stacks;
        result.san_delta += def.modifier.periodic_san * inst.stacks;
        if (inst.remaining == 0) {
            i += 1;
            continue;
        }
        board.items[i].remaining -= 1;
        if (board.items[i].remaining == 0) {
            board.items[i] = board.items[board.len - 1];
            board.len -= 1;
            result.expired += 1;
            continue;
        }
        i += 1;
    }
    return result;
}

test "temporary modifiers do not require mutating definitions" {
    const defs = [_]Definition{
        .{
            .id = "bless",
            .source = .talent,
            .modifier = .{ .attr = .wisdom, .attr_delta = 5, .check_delta = 10 },
            .duration = 2,
        },
    };
    var board = Board{};
    try apply(&board, &defs, "bless");
    try std.testing.expectEqual(@as(i16, 5), attrBonus(board, &defs, .wisdom));
    try std.testing.expectEqual(@as(i16, 0), attrBonus(board, &defs, .strength));
    try std.testing.expectEqual(@as(i16, 10), checkBonus(board, &defs));
    try std.testing.expectEqualStrings("bless", defs[0].id);
}

test "stack refresh and expiry" {
    const defs = [_]Definition{
        .{
            .id = "poison",
            .source = .condition,
            .modifier = .{ .periodic_hp = -1 },
            .duration = 2,
            .max_stacks = 3,
            .stack_policy = .stack,
        },
    };
    var board = Board{};
    try apply(&board, &defs, "poison");
    try apply(&board, &defs, "poison");
    try std.testing.expectEqual(@as(u8, 2), board.items[0].stacks);
    const first = tick(&board, &defs);
    try std.testing.expectEqual(@as(i16, -2), first.hp_delta);
    try std.testing.expectEqual(@as(u8, 1), board.len);
    const second = tick(&board, &defs);
    try std.testing.expectEqual(@as(u8, 1), second.expired);
    try std.testing.expectEqual(@as(u8, 0), board.len);
}

test "unknown effect is rejected" {
    var board = Board{};
    try std.testing.expectError(error.UnknownEffect, apply(&board, &.{}, "missing"));
}
