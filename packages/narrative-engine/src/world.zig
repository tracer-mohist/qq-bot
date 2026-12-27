//! World-state clocks, flags, facts, and visibility.

const std = @import("std");
const scene = @import("scene.zig");

pub const max_clocks: usize = 16;
pub const max_flags: usize = 64;
pub const max_facts: usize = 64;
pub const max_stats: usize = 128;
pub const max_clock_size: u8 = 12;
pub const max_text_len: usize = 240;

pub const Visibility = enum {
    public,
    hidden,
    owner,
    gm,
};

/// History-path visibility from the interaction-tree contract.
pub const PathVisibility = enum {
    public,
    player,
    gm,
};

pub const Audience = union(enum) {
    gm,
    npc,
    group,
    log,
    biography,
    player: []const u8,
};

pub const ClockDef = struct {
    id: []const u8,
    value: u8 = 0,
    max: u8,
};

pub const Clock = struct {
    id: []u8,
    value: u8,
    max: u8,

    pub fn filled(self: Clock) bool {
        return self.value >= self.max;
    }
};

pub const Flag = struct {
    id: []u8,
    value: bool,
    visibility: Visibility = .public,
    owner: ?[]u8 = null,
};

pub const Fact = struct {
    key: []u8,
    value: []u8,
    visibility: Visibility = .public,
    owner: ?[]u8 = null,
};

pub const Stat = struct {
    actor: []u8,
    name: []u8,
    value: i32,
};

pub const WorldError = error{
    InvalidId,
    InvalidClock,
    TooManyClocks,
    DuplicateClock,
    UnknownClock,
    TooManyFlags,
    TooManyFacts,
    TooManyStats,
    TextTooLong,
    MissingOwner,
    OutOfMemory,
};

pub const World = struct {
    clocks: std.ArrayList(Clock) = .empty,
    flags: std.ArrayList(Flag) = .empty,
    facts: std.ArrayList(Fact) = .empty,
    stats: std.ArrayList(Stat) = .empty,

    pub fn deinit(self: *World, gpa: std.mem.Allocator) void {
        for (self.clocks.items) |clock| gpa.free(clock.id);
        self.clocks.deinit(gpa);
        for (self.flags.items) |flag| freeFlag(gpa, flag);
        self.flags.deinit(gpa);
        for (self.facts.items) |fact| freeFact(gpa, fact);
        self.facts.deinit(gpa);
        for (self.stats.items) |stat| {
            gpa.free(stat.actor);
            gpa.free(stat.name);
        }
        self.stats.deinit(gpa);
        self.* = .{};
    }

    pub fn addClock(self: *World, gpa: std.mem.Allocator, def: ClockDef) WorldError!void {
        if (!scene.validId(def.id)) return error.InvalidId;
        if (def.max == 0 or def.max > max_clock_size) return error.InvalidClock;
        if (def.value > def.max) return error.InvalidClock;
        if (self.findClock(def.id) != null) return error.DuplicateClock;
        if (self.clocks.items.len >= max_clocks) return error.TooManyClocks;
        const id = try gpa.dupe(u8, def.id);
        errdefer gpa.free(id);
        try self.clocks.append(gpa, .{ .id = id, .value = def.value, .max = def.max });
    }

    pub fn findClock(self: *const World, id: []const u8) ?*const Clock {
        for (self.clocks.items) |*clock| {
            if (std.mem.eql(u8, clock.id, id)) return clock;
        }
        return null;
    }

    fn findClockMut(self: *World, id: []const u8) ?*Clock {
        for (self.clocks.items) |*clock| {
            if (std.mem.eql(u8, clock.id, id)) return clock;
        }
        return null;
    }

    pub fn tickClock(self: *World, id: []const u8, delta: i8) WorldError!void {
        const clock = self.findClockMut(id) orelse return error.UnknownClock;
        const next = @as(i16, clock.value) + delta;
        if (next < 0) {
            clock.value = 0;
        } else if (next > clock.max) {
            clock.value = clock.max;
        } else {
            clock.value = @intCast(next);
        }
    }

    pub fn flagValue(self: *const World, id: []const u8) bool {
        for (self.flags.items) |flag| {
            if (std.mem.eql(u8, flag.id, id)) return flag.value;
        }
        return false;
    }

    pub fn setFlag(self: *World, gpa: std.mem.Allocator, id: []const u8, value: bool) WorldError!void {
        try self.setFlagVis(gpa, id, value, .public, null);
    }

    pub fn setFlagVis(
        self: *World,
        gpa: std.mem.Allocator,
        id: []const u8,
        value: bool,
        visibility: Visibility,
        owner: ?[]const u8,
    ) WorldError!void {
        if (!scene.validId(id)) return error.InvalidId;
        if (visibility == .owner) {
            const who = owner orelse return error.MissingOwner;
            if (!scene.validId(who)) return error.InvalidId;
        }
        for (self.flags.items) |*flag| {
            if (!std.mem.eql(u8, flag.id, id)) continue;
            flag.value = value;
            flag.visibility = visibility;
            if (flag.owner) |old| gpa.free(old);
            flag.owner = if (owner) |who| try gpa.dupe(u8, who) else null;
            return;
        }
        if (self.flags.items.len >= max_flags) return error.TooManyFlags;
        const owned_id = try gpa.dupe(u8, id);
        errdefer gpa.free(owned_id);
        const owned_owner = if (owner) |who| try gpa.dupe(u8, who) else null;
        errdefer if (owned_owner) |who| gpa.free(who);
        try self.flags.append(gpa, .{
            .id = owned_id,
            .value = value,
            .visibility = visibility,
            .owner = owned_owner,
        });
    }

    pub fn factValue(self: *const World, key: []const u8) ?[]const u8 {
        for (self.facts.items) |fact| {
            if (std.mem.eql(u8, fact.key, key)) return fact.value;
        }
        return null;
    }

    pub fn setFact(self: *World, gpa: std.mem.Allocator, key: []const u8, value: []const u8) WorldError!void {
        try self.setFactVis(gpa, key, value, .public, null);
    }

    pub fn setFactVis(
        self: *World,
        gpa: std.mem.Allocator,
        key: []const u8,
        value: []const u8,
        visibility: Visibility,
        owner: ?[]const u8,
    ) WorldError!void {
        if (!scene.validId(key)) return error.InvalidId;
        if (value.len > max_text_len) return error.TextTooLong;
        if (visibility == .owner) {
            const who = owner orelse return error.MissingOwner;
            if (!scene.validId(who)) return error.InvalidId;
        }
        for (self.facts.items) |*fact| {
            if (!std.mem.eql(u8, fact.key, key)) continue;
            gpa.free(fact.value);
            fact.value = try gpa.dupe(u8, value);
            fact.visibility = visibility;
            if (fact.owner) |old| gpa.free(old);
            fact.owner = if (owner) |who| try gpa.dupe(u8, who) else null;
            return;
        }
        if (self.facts.items.len >= max_facts) return error.TooManyFacts;
        const owned_key = try gpa.dupe(u8, key);
        errdefer gpa.free(owned_key);
        const owned_value = try gpa.dupe(u8, value);
        errdefer gpa.free(owned_value);
        const owned_owner = if (owner) |who| try gpa.dupe(u8, who) else null;
        errdefer if (owned_owner) |who| gpa.free(who);
        try self.facts.append(gpa, .{
            .key = owned_key,
            .value = owned_value,
            .visibility = visibility,
            .owner = owned_owner,
        });
    }

    pub fn statValue(self: *const World, actor: []const u8, name: []const u8) ?i32 {
        for (self.stats.items) |stat| {
            if (std.mem.eql(u8, stat.actor, actor) and std.mem.eql(u8, stat.name, name)) return stat.value;
        }
        return null;
    }

    /// Records a host-committed stat. narrative-engine does not decide the value.
    pub fn commitStat(
        self: *World,
        gpa: std.mem.Allocator,
        actor: []const u8,
        name: []const u8,
        value: i32,
    ) WorldError!void {
        if (!scene.validId(actor) or !scene.validId(name)) return error.InvalidId;
        for (self.stats.items) |*stat| {
            if (std.mem.eql(u8, stat.actor, actor) and std.mem.eql(u8, stat.name, name)) {
                stat.value = value;
                return;
            }
        }
        if (self.stats.items.len >= max_stats) return error.TooManyStats;
        const owned_actor = try gpa.dupe(u8, actor);
        errdefer gpa.free(owned_actor);
        const owned_name = try gpa.dupe(u8, name);
        errdefer gpa.free(owned_name);
        try self.stats.append(gpa, .{ .actor = owned_actor, .name = owned_name, .value = value });
    }
};

pub fn visibleTo(visibility: Visibility, owner: ?[]const u8, audience: Audience) bool {
    return switch (audience) {
        .gm => true,
        .npc, .group, .log, .biography => visibility == .public,
        .player => |id| switch (visibility) {
            .public => true,
            .hidden, .gm => false,
            .owner => owner != null and std.mem.eql(u8, owner.?, id),
        },
    };
}

pub fn pathVisibleTo(visibility: PathVisibility, owner: ?[]const u8, audience: Audience) bool {
    return switch (audience) {
        .gm => true,
        .npc, .group, .log, .biography => visibility == .public,
        .player => |id| switch (visibility) {
            .public => true,
            .gm => false,
            .player => owner != null and std.mem.eql(u8, owner.?, id),
        },
    };
}

fn freeFlag(gpa: std.mem.Allocator, flag: Flag) void {
    gpa.free(flag.id);
    if (flag.owner) |owner| gpa.free(owner);
}

fn freeFact(gpa: std.mem.Allocator, fact: Fact) void {
    gpa.free(fact.key);
    gpa.free(fact.value);
    if (fact.owner) |owner| gpa.free(owner);
}

test "clocks clamp and report filled" {
    const gpa = std.testing.allocator;
    var world: World = .{};
    defer world.deinit(gpa);
    try world.addClock(gpa, .{ .id = "alarm", .max = 4 });
    try world.tickClock("alarm", 3);
    try std.testing.expectEqual(@as(u8, 3), world.findClock("alarm").?.value);
    try world.tickClock("alarm", 5);
    try std.testing.expect(world.findClock("alarm").?.filled());
    try world.tickClock("alarm", -9);
    try std.testing.expectEqual(@as(u8, 0), world.findClock("alarm").?.value);
}

test "hidden facts stay off public audiences" {
    try std.testing.expect(visibleTo(.hidden, null, .gm));
    try std.testing.expect(!visibleTo(.hidden, null, .group));
    try std.testing.expect(!visibleTo(.hidden, null, .npc));
    try std.testing.expect(!visibleTo(.hidden, null, .biography));
    try std.testing.expect(!visibleTo(.hidden, null, .log));
    try std.testing.expect(!visibleTo(.owner, "u1", .{ .player = "u2" }));
    try std.testing.expect(visibleTo(.owner, "u1", .{ .player = "u1" }));
}

test "committed stats upsert without inventing values" {
    const gpa = std.testing.allocator;
    var world: World = .{};
    defer world.deinit(gpa);
    try world.commitStat(gpa, "p1", "hp", 8);
    try world.commitStat(gpa, "p1", "hp", 5);
    try std.testing.expectEqual(@as(i32, 5), world.statValue("p1", "hp").?);
}

// Local dice stand-ins until packages/trpg-core is on this branch.

pub const max_dice_count: u8 = 20;
pub const max_dice_sides: u16 = 1000;
pub const max_expr_len: usize = 32;

pub const CheckKind = enum {
    raw,
    d20,
    d100,
};

pub const Expr = struct {
    count: u8,
    sides: u16,
    modifier: i16 = 0,

    pub fn kind(self: Expr) CheckKind {
        if (self.count == 1 and self.sides == 20) return .d20;
        if (self.count == 1 and self.sides == 100) return .d100;
        return .raw;
    }
};

pub const ParseError = error{
    Empty,
    InvalidExpr,
    CountOutOfRange,
    SidesOutOfRange,
    ModifierOutOfRange,
};

pub const Roll = struct {
    expr: Expr,
    faces: [max_dice_count]u16 = @splat(0),
    face_count: u8 = 0,
    total: i32 = 0,
};

pub const Check = struct {
    kind: CheckKind,
    dc: ?i16 = null,
    total: i32,
    success: ?bool = null,
};

pub fn parseExpr(text: []const u8) ParseError!Expr {
    const trimmed = std.mem.trim(u8, text, " \t");
    if (trimmed.len == 0) return error.Empty;
    if (trimmed.len > max_expr_len) return error.InvalidExpr;

    var i: usize = 0;
    var count: u32 = 1;
    if (trimmed[0] != 'd' and trimmed[0] != 'D') {
        const count_end = scanDigits(trimmed, 0) orelse return error.InvalidExpr;
        count = parseU32(trimmed[0..count_end]) orelse return error.InvalidExpr;
        i = count_end;
    }
    if (i >= trimmed.len or (trimmed[i] != 'd' and trimmed[i] != 'D')) return error.InvalidExpr;
    i += 1;
    const sides_end = scanDigits(trimmed, i) orelse return error.InvalidExpr;
    const sides = parseU32(trimmed[i..sides_end]) orelse return error.InvalidExpr;
    i = sides_end;

    var modifier: i32 = 0;
    if (i < trimmed.len) {
        const sign: i32 = switch (trimmed[i]) {
            '+' => 1,
            '-' => -1,
            else => return error.InvalidExpr,
        };
        i += 1;
        const mod_end = scanDigits(trimmed, i) orelse return error.InvalidExpr;
        if (mod_end != trimmed.len) return error.InvalidExpr;
        const mag = parseU32(trimmed[i..mod_end]) orelse return error.InvalidExpr;
        modifier = sign * @as(i32, @intCast(mag));
    }

    if (count == 0 or count > max_dice_count) return error.CountOutOfRange;
    if (sides < 2 or sides > max_dice_sides) return error.SidesOutOfRange;
    if (modifier < std.math.minInt(i16) or modifier > std.math.maxInt(i16)) return error.ModifierOutOfRange;

    return .{
        .count = @intCast(count),
        .sides = @intCast(sides),
        .modifier = @intCast(modifier),
    };
}

pub fn formatExpr(expr: Expr, buf: []u8) error{NoSpaceLeft}![]const u8 {
    if (expr.modifier == 0) {
        return std.fmt.bufPrint(buf, "{d}d{d}", .{ expr.count, expr.sides });
    }
    if (expr.modifier > 0) {
        return std.fmt.bufPrint(buf, "{d}d{d}+{d}", .{ expr.count, expr.sides, expr.modifier });
    }
    return std.fmt.bufPrint(buf, "{d}d{d}{d}", .{ expr.count, expr.sides, expr.modifier });
}

pub fn roll(expr: Expr, random: std.Random) Roll {
    var result: Roll = .{ .expr = expr, .face_count = expr.count };
    var total: i32 = expr.modifier;
    var i: u8 = 0;
    while (i < expr.count) : (i += 1) {
        const face = random.intRangeAtMost(u16, 1, expr.sides);
        result.faces[i] = face;
        total += face;
    }
    result.total = total;
    return result;
}

pub fn evaluateCheck(kind: CheckKind, total: i32, dc: ?i16) Check {
    return .{
        .kind = kind,
        .dc = dc,
        .total = total,
        .success = if (dc) |threshold| switch (kind) {
            .d100 => total <= threshold,
            .d20, .raw => total >= threshold,
        } else null,
    };
}

fn scanDigits(text: []const u8, start: usize) ?usize {
    if (start >= text.len or !std.ascii.isDigit(text[start])) return null;
    var i = start;
    while (i < text.len and std.ascii.isDigit(text[i])) : (i += 1) {}
    return i;
}

fn parseU32(text: []const u8) ?u32 {
    return std.fmt.parseInt(u32, text, 10) catch null;
}

test "parseExpr accepts common dice forms" {
    const simple = try parseExpr("1d20");
    try std.testing.expectEqual(@as(u8, 1), simple.count);
    try std.testing.expectEqual(@as(u16, 20), simple.sides);
    try std.testing.expectEqual(@as(i16, 0), simple.modifier);
    try std.testing.expectEqual(CheckKind.d20, simple.kind());

    const implicit = try parseExpr("d100");
    try std.testing.expectEqual(@as(u8, 1), implicit.count);
    try std.testing.expectEqual(CheckKind.d100, implicit.kind());

    const modified = try parseExpr("2d6+3");
    try std.testing.expectEqual(@as(u8, 2), modified.count);
    try std.testing.expectEqual(@as(i16, 3), modified.modifier);

    const penalty = try parseExpr(" 4d8-1 ");
    try std.testing.expectEqual(@as(i16, -1), penalty.modifier);
}

test "parseExpr rejects invalid forms and trailing garbage" {
    try std.testing.expectError(error.Empty, parseExpr(""));
    try std.testing.expectError(error.InvalidExpr, parseExpr("d"));
    try std.testing.expectError(error.InvalidExpr, parseExpr("2d6+"));
    try std.testing.expectError(error.InvalidExpr, parseExpr("1d20+1foo"));
    try std.testing.expectError(error.InvalidExpr, parseExpr("1d20 foo"));
    try std.testing.expectError(error.CountOutOfRange, parseExpr("0d6"));
    try std.testing.expectError(error.SidesOutOfRange, parseExpr("1d1"));
    try std.testing.expectError(error.CountOutOfRange, parseExpr("21d6"));
}

test "seeded roll is deterministic and stays in range" {
    var prng_a = std.Random.DefaultPrng.init(42);
    var prng_b = std.Random.DefaultPrng.init(42);
    const expr = try parseExpr("3d6+1");
    const a = roll(expr, prng_a.random());
    const b = roll(expr, prng_b.random());
    try std.testing.expectEqual(a.total, b.total);
    try std.testing.expectEqual(@as(u8, 3), a.face_count);
    try std.testing.expect(a.total >= 4 and a.total <= 19);
}

test "evaluateCheck compares against DC" {
    const hit = evaluateCheck(.d20, 15, 12);
    try std.testing.expectEqual(true, hit.success.?);
    const miss = evaluateCheck(.d20, 8, 12);
    try std.testing.expectEqual(false, miss.success.?);
    const raw = evaluateCheck(.raw, 8, null);
    try std.testing.expect(raw.success == null);
}

test "d100 succeeds only when the roll is at most the target" {
    const under = evaluateCheck(.d100, 12, 40);
    try std.testing.expectEqual(true, under.success.?);
    const over = evaluateCheck(.d100, 41, 40);
    try std.testing.expectEqual(false, over.success.?);
    const equal = evaluateCheck(.d100, 40, 40);
    try std.testing.expectEqual(true, equal.success.?);
    const high_roll_low_target = evaluateCheck(.d100, 40, 12);
    try std.testing.expectEqual(false, high_roll_low_target.success.?);
}

test "formatExpr writes compact notation" {
    var buf: [max_expr_len]u8 = undefined;
    try std.testing.expectEqualStrings("1d20", try formatExpr(.{ .count = 1, .sides = 20 }, &buf));
    try std.testing.expectEqualStrings("2d6+3", try formatExpr(.{ .count = 2, .sides = 6, .modifier = 3 }, &buf));
    try std.testing.expectEqualStrings("1d8-2", try formatExpr(.{ .count = 1, .sides = 8, .modifier = -2 }, &buf));
}
