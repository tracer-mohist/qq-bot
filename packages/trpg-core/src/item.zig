//! Immutable item definitions and runtime instances with durability.

const std = @import("std");
const effect = @import("effect.zig");

pub const max_items: u8 = 32;
pub const max_id_len: u8 = 32;

pub const Definition = struct {
    id: []const u8,
    max_durability: u16 = 1,
    effect_id: ?[]const u8 = null,
    consumable: bool = false,
};

pub const Instance = struct {
    def_index: u8,
    durability: u16,
    quantity: u16,
};

pub const Bag = struct {
    items: [max_items]Instance = undefined,
    len: u8 = 0,

    pub fn slice(self: *const Bag) []const Instance {
        return self.items[0..self.len];
    }
};

pub const Error = error{
    UnknownItem,
    ItemCapacity,
    InvalidId,
    InvalidQuantity,
    BrokenItem,
    EmptyStack,
};

pub fn findDef(defs: []const Definition, id: []const u8) ?u8 {
    for (defs, 0..) |def, index| {
        if (std.mem.eql(u8, def.id, id)) return @intCast(index);
    }
    return null;
}

pub fn add(bag: *Bag, defs: []const Definition, id: []const u8, quantity: u16) Error!void {
    if (id.len == 0 or id.len > max_id_len) return error.InvalidId;
    if (quantity == 0) return error.InvalidQuantity;
    const def_index = findDef(defs, id) orelse return error.UnknownItem;
    var i: u8 = 0;
    while (i < bag.len) : (i += 1) {
        if (bag.items[i].def_index != def_index) continue;
        bag.items[i].quantity = std.math.add(u16, bag.items[i].quantity, quantity) catch return error.InvalidQuantity;
        return;
    }
    if (bag.len >= max_items) return error.ItemCapacity;
    bag.items[bag.len] = .{
        .def_index = def_index,
        .durability = defs[def_index].max_durability,
        .quantity = quantity,
    };
    bag.len += 1;
}

pub const UseResult = struct {
    effect_id: ?[]const u8,
    broke: bool,
    remaining_durability: u16,
    remaining_quantity: u16,
};

pub fn use(bag: *Bag, defs: []const Definition, id: []const u8) Error!UseResult {
    const def_index = findDef(defs, id) orelse return error.UnknownItem;
    var i: u8 = 0;
    while (i < bag.len) : (i += 1) {
        if (bag.items[i].def_index != def_index) continue;
        if (bag.items[i].quantity == 0) return error.EmptyStack;
        if (bag.items[i].durability == 0) return error.BrokenItem;

        bag.items[i].durability -= 1;
        const def = defs[def_index];
        if (def.consumable) {
            bag.items[i].quantity -= 1;
            if (bag.items[i].quantity > 0) {
                bag.items[i].durability = def.max_durability;
            }
        }
        const broke = bag.items[i].durability == 0;
        const result = UseResult{
            .effect_id = def.effect_id,
            .broke = broke,
            .remaining_durability = bag.items[i].durability,
            .remaining_quantity = bag.items[i].quantity,
        };
        if (bag.items[i].quantity == 0) {
            bag.items[i] = bag.items[bag.len - 1];
            bag.len -= 1;
        }
        return result;
    }
    return error.EmptyStack;
}

pub fn repair(bag: *Bag, defs: []const Definition, id: []const u8, amount: u16) Error!u16 {
    const def_index = findDef(defs, id) orelse return error.UnknownItem;
    var i: u8 = 0;
    while (i < bag.len) : (i += 1) {
        if (bag.items[i].def_index != def_index) continue;
        const max = defs[def_index].max_durability;
        const next = @min(max, bag.items[i].durability + amount);
        bag.items[i].durability = next;
        return next;
    }
    return error.EmptyStack;
}

test "durability drops and a broken item cannot be used" {
    const defs = [_]Definition{
        .{ .id = "lantern", .max_durability = 2, .effect_id = "light" },
    };
    var bag = Bag{};
    try add(&bag, &defs, "lantern", 1);
    const first = try use(&bag, &defs, "lantern");
    try std.testing.expectEqual(@as(u16, 1), first.remaining_durability);
    try std.testing.expect(!first.broke);
    const second = try use(&bag, &defs, "lantern");
    try std.testing.expect(second.broke);
    try std.testing.expectError(error.BrokenItem, use(&bag, &defs, "lantern"));
    try std.testing.expectEqual(@as(u16, 2), try repair(&bag, &defs, "lantern", 5));
}

test "consumable stacks shrink and reject unknown ids" {
    const defs = [_]Definition{
        .{ .id = "tonic", .max_durability = 1, .consumable = true, .effect_id = "heal" },
    };
    var bag = Bag{};
    try add(&bag, &defs, "tonic", 2);
    _ = try use(&bag, &defs, "tonic");
    try std.testing.expectEqual(@as(u16, 1), bag.items[0].quantity);
    _ = try use(&bag, &defs, "tonic");
    try std.testing.expectEqual(@as(u8, 0), bag.len);
    try std.testing.expectError(error.UnknownItem, add(&bag, &defs, "missing", 1));
    try std.testing.expectError(error.InvalidQuantity, add(&bag, &defs, "tonic", 0));
}
