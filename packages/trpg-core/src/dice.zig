//! Strict dice expression parser and evaluator.
//!
//! Grammar (ASCII, case-insensitive keywords):
//!   expr  := ['+'|'-'] term { ('+'|'-') term }
//!   term  := dice | integer
//!   dice  := [integer] 'd' integer [keep]
//!   keep  := ('kh'|'kl') [integer] | 'adv' | 'dis'
//!
//! `adv` keeps the lowest die and `dis` keeps the highest die, matching the
//! d100 check polarity used by this engine. A single die with `adv` or `dis`
//! is rolled twice. Trailing garbage is always rejected.

const std = @import("std");
const rng_mod = @import("rng.zig");

pub const max_dice: u8 = 100;
pub const max_sides: u16 = 1000;
pub const max_terms: u8 = 16;
pub const max_expr_len: usize = 128;

pub const Keep = union(enum) {
    none,
    high: u8,
    low: u8,
};

pub const Term = union(enum) {
    constant: i32,
    dice: DiceTerm,
};

pub const DiceTerm = struct {
    sign: i8,
    count: u8,
    sides: u16,
    keep: Keep,
};

pub const Expr = struct {
    terms: [max_terms]Term,
    len: u8,

    pub fn termSlice(self: *const Expr) []const Term {
        return self.terms[0..self.len];
    }
};

pub const Face = struct {
    value: u16,
    kept: bool,
};

pub const Group = struct {
    sign: i8,
    sides: u16,
    faces: [max_dice]Face,
    count: u8,

    pub fn faceSlice(self: *const Group) []const Face {
        return self.faces[0..self.count];
    }
};

pub const Roll = struct {
    total: i32,
    groups: [max_terms]Group,
    group_count: u8,
    constant: i32,

    pub fn groupSlice(self: *const Roll) []const Group {
        return self.groups[0..self.group_count];
    }
};

pub const ParseError = error{
    Empty,
    TooLong,
    UnexpectedChar,
    UnexpectedEnd,
    InvalidCount,
    InvalidSides,
    InvalidKeep,
    TooManyDice,
    TooManyTerms,
    Overflow,
    TrailingInput,
};

pub const EvalError = ParseError || rng_mod.Error || error{Overflow};

pub fn parse(source: []const u8) ParseError!Expr {
    if (source.len == 0) return error.Empty;
    if (source.len > max_expr_len) return error.TooLong;

    var parser = Parser{ .source = source, .index = 0 };
    parser.skipSpace();
    if (parser.eof()) return error.Empty;

    var expr = Expr{ .terms = undefined, .len = 0 };
    var sign: i8 = 1;
    if (parser.peek()) |ch| {
        if (ch == '+' or ch == '-') {
            sign = if (ch == '-') -1 else 1;
            parser.index += 1;
            parser.skipSpace();
        }
    }

    try parser.parseTerm(&expr, sign);
    while (true) {
        parser.skipSpace();
        const ch = parser.peek() orelse break;
        if (ch != '+' and ch != '-') break;
        parser.index += 1;
        parser.skipSpace();
        try parser.parseTerm(&expr, if (ch == '-') -1 else 1);
    }

    parser.skipSpace();
    if (!parser.eof()) return error.TrailingInput;
    if (expr.len == 0) return error.Empty;
    return expr;
}

pub fn evaluate(rng: *rng_mod.Rng, expr: Expr) EvalError!Roll {
    var roll = Roll{
        .total = 0,
        .groups = undefined,
        .group_count = 0,
        .constant = 0,
    };

    for (expr.termSlice()) |term| {
        switch (term) {
            .constant => |value| {
                roll.constant = try addI32(roll.constant, value);
                roll.total = try addI32(roll.total, value);
            },
            .dice => |dice| {
                var group = Group{
                    .sign = dice.sign,
                    .sides = dice.sides,
                    .faces = undefined,
                    .count = dice.count,
                };
                var i: u8 = 0;
                while (i < dice.count) : (i += 1) {
                    group.faces[i] = .{
                        .value = try rng.die(dice.sides),
                        .kept = true,
                    };
                }
                applyKeep(&group, dice.keep);
                var subtotal: i32 = 0;
                for (group.faceSlice()) |face| {
                    if (!face.kept) continue;
                    subtotal = try addI32(subtotal, face.value);
                }
                if (dice.sign < 0) subtotal = -subtotal;
                roll.total = try addI32(roll.total, subtotal);
                roll.groups[roll.group_count] = group;
                roll.group_count += 1;
            },
        }
    }
    return roll;
}

pub fn rollExpr(rng: *rng_mod.Rng, source: []const u8) EvalError!Roll {
    return evaluate(rng, try parse(source));
}

/// Format `expr` so negative modifiers appear as `-N`, never `+-N`.
pub fn format(allocator: std.mem.Allocator, expr: Expr) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    for (expr.termSlice(), 0..) |term, index| {
        switch (term) {
            .constant => |value| {
                if (index == 0) {
                    try appendInt(allocator, &out, value);
                } else if (value < 0) {
                    try out.append(allocator, '-');
                    try appendInt(allocator, &out, -value);
                } else {
                    try out.append(allocator, '+');
                    try appendInt(allocator, &out, value);
                }
            },
            .dice => |dice| {
                if (index == 0) {
                    if (dice.sign < 0) try out.append(allocator, '-');
                } else {
                    try out.append(allocator, if (dice.sign < 0) '-' else '+');
                }
                try appendInt(allocator, &out, dice.count);
                try out.append(allocator, 'd');
                try appendInt(allocator, &out, dice.sides);
                switch (dice.keep) {
                    .none => {},
                    .high => |n| {
                        try out.appendSlice(allocator, "kh");
                        try appendInt(allocator, &out, n);
                    },
                    .low => |n| {
                        try out.appendSlice(allocator, "kl");
                        try appendInt(allocator, &out, n);
                    },
                }
            },
        }
    }
    return out.toOwnedSlice(allocator);
}

fn applyKeep(group: *Group, keep: Keep) void {
    const want: u8 = switch (keep) {
        .none => return,
        .high => |n| n,
        .low => |n| n,
    };
    if (want >= group.count) return;

    var kept_flags: [max_dice]bool = @splat(false);
    var selected: u8 = 0;
    while (selected < want) : (selected += 1) {
        var best_index: ?u8 = null;
        var i: u8 = 0;
        while (i < group.count) : (i += 1) {
            if (kept_flags[i]) continue;
            if (best_index) |current| {
                const better = switch (keep) {
                    .high => group.faces[i].value > group.faces[current].value,
                    .low => group.faces[i].value < group.faces[current].value,
                    .none => false,
                };
                if (better) best_index = i;
            } else {
                best_index = i;
            }
        }
        kept_flags[best_index.?] = true;
    }
    var i: u8 = 0;
    while (i < group.count) : (i += 1) {
        group.faces[i].kept = kept_flags[i];
    }
}

fn addI32(a: i32, b: i32) error{Overflow}!i32 {
    return std.math.add(i32, a, b) catch return error.Overflow;
}

fn appendInt(allocator: std.mem.Allocator, out: *std.ArrayList(u8), value: anytype) !void {
    var buf: [16]u8 = undefined;
    const text = try std.fmt.bufPrint(&buf, "{d}", .{value});
    try out.appendSlice(allocator, text);
}

const Parser = struct {
    source: []const u8,
    index: usize,

    fn eof(self: Parser) bool {
        return self.index >= self.source.len;
    }

    fn peek(self: Parser) ?u8 {
        if (self.eof()) return null;
        return self.source[self.index];
    }

    fn skipSpace(self: *Parser) void {
        while (self.peek()) |ch| {
            if (ch != ' ' and ch != '\t') break;
            self.index += 1;
        }
    }

    fn parseTerm(self: *Parser, expr: *Expr, sign: i8) ParseError!void {
        if (expr.len >= max_terms) return error.TooManyTerms;
        const ch = self.peek() orelse return error.UnexpectedEnd;
        if (ch == 'd' or ch == 'D' or std.ascii.isDigit(ch)) {
            if (try self.tryParseDice(sign)) |dice| {
                expr.terms[expr.len] = .{ .dice = dice };
                expr.len += 1;
                return;
            }
            const value = try self.parseInt();
            const signed: i32 = if (sign < 0) -value else value;
            expr.terms[expr.len] = .{ .constant = signed };
            expr.len += 1;
            return;
        }
        return error.UnexpectedChar;
    }

    fn tryParseDice(self: *Parser, sign: i8) ParseError!?DiceTerm {
        const start = self.index;
        var count: u32 = 1;
        var saw_count = false;
        if (self.peek()) |ch| {
            if (std.ascii.isDigit(ch)) {
                count = try self.parseUint();
                saw_count = true;
            }
        }
        const marker = self.peek() orelse {
            self.index = start;
            return null;
        };
        if (marker != 'd' and marker != 'D') {
            self.index = start;
            return null;
        }
        self.index += 1;
        if (self.peek() == null or !std.ascii.isDigit(self.peek().?)) {
            return error.InvalidSides;
        }
        const sides_u = try self.parseUint();
        if (count == 0) return error.InvalidCount;
        if (count > max_dice) return error.TooManyDice;
        if (sides_u == 0 or sides_u > max_sides) return error.InvalidSides;
        if (!saw_count) count = 1;

        var dice = DiceTerm{
            .sign = sign,
            .count = @intCast(count),
            .sides = @intCast(sides_u),
            .keep = .none,
        };
        try self.parseKeep(&dice);
        return dice;
    }

    fn parseKeep(self: *Parser, dice: *DiceTerm) ParseError!void {
        const start = self.index;
        if (self.matchKeyword("adv")) {
            if (dice.count == 1) dice.count = 2;
            if (dice.count > max_dice) return error.TooManyDice;
            dice.keep = .{ .low = 1 };
            return;
        }
        if (self.matchKeyword("dis")) {
            if (dice.count == 1) dice.count = 2;
            if (dice.count > max_dice) return error.TooManyDice;
            dice.keep = .{ .high = 1 };
            return;
        }
        const high = self.matchKeyword("kh");
        const low = if (!high) self.matchKeyword("kl") else false;
        if (!high and !low) {
            self.index = start;
            return;
        }
        var keep_n: u32 = 1;
        if (self.peek()) |ch| {
            if (std.ascii.isDigit(ch)) keep_n = try self.parseUint();
        }
        if (keep_n == 0 or keep_n > dice.count) return error.InvalidKeep;
        dice.keep = if (high) .{ .high = @intCast(keep_n) } else .{ .low = @intCast(keep_n) };
    }

    fn matchKeyword(self: *Parser, keyword: []const u8) bool {
        if (self.index + keyword.len > self.source.len) return false;
        const slice = self.source[self.index .. self.index + keyword.len];
        if (!std.ascii.eqlIgnoreCase(slice, keyword)) return false;
        const next_index = self.index + keyword.len;
        if (next_index < self.source.len) {
            const next = self.source[next_index];
            if (std.ascii.isAlphabetic(next)) return false;
        }
        self.index = next_index;
        return true;
    }

    fn parseInt(self: *Parser) ParseError!i32 {
        const value = try self.parseUint();
        if (value > std.math.maxInt(i32)) return error.Overflow;
        return @intCast(value);
    }

    fn parseUint(self: *Parser) ParseError!u32 {
        const start = self.index;
        var value: u32 = 0;
        var saw = false;
        while (self.peek()) |ch| {
            if (!std.ascii.isDigit(ch)) break;
            saw = true;
            const digit: u32 = ch - '0';
            value = std.math.mul(u32, value, 10) catch return error.Overflow;
            value = std.math.add(u32, value, digit) catch return error.Overflow;
            self.index += 1;
        }
        if (!saw) {
            self.index = start;
            return error.UnexpectedChar;
        }
        return value;
    }
};

test "parse common expressions" {
    const a = try parse("1d20");
    try std.testing.expectEqual(@as(u8, 1), a.terms[0].dice.count);
    try std.testing.expectEqual(@as(u16, 20), a.terms[0].dice.sides);

    const b = try parse("d6");
    try std.testing.expectEqual(@as(u8, 1), b.terms[0].dice.count);

    const c = try parse("2d6+3");
    try std.testing.expectEqual(@as(u8, 2), c.len);
    try std.testing.expectEqual(@as(i32, 3), c.terms[1].constant);

    const d = try parse("4d6kh3");
    try std.testing.expectEqual(Keep{ .high = 3 }, d.terms[0].dice.keep);

    const e = try parse("4d6kl1");
    try std.testing.expectEqual(Keep{ .low = 1 }, e.terms[0].dice.keep);
}

test "advantage keeps low and disadvantage keeps high" {
    const adv = try parse("d100adv");
    try std.testing.expectEqual(@as(u8, 2), adv.terms[0].dice.count);
    try std.testing.expectEqual(Keep{ .low = 1 }, adv.terms[0].dice.keep);

    const dis = try parse("2d100dis");
    try std.testing.expectEqual(Keep{ .high = 1 }, dis.terms[0].dice.keep);

    var rng = rng_mod.Rng.init(12345);
    const rolled_adv = try evaluate(&rng, adv);
    const faces = rolled_adv.groups[0].faceSlice();
    try std.testing.expectEqual(@as(u8, 2), faces.len);
    const kept = if (faces[0].kept) faces[0].value else faces[1].value;
    try std.testing.expectEqual(@min(faces[0].value, faces[1].value), kept);

    var rng2 = rng_mod.Rng.init(12345);
    const rolled_dis = try evaluate(&rng2, dis);
    const faces_dis = rolled_dis.groups[0].faceSlice();
    const kept_dis = if (faces_dis[0].kept) faces_dis[0].value else faces_dis[1].value;
    try std.testing.expectEqual(@max(faces_dis[0].value, faces_dis[1].value), kept_dis);
}

test "reject invalid expressions strictly" {
    try std.testing.expectError(error.Empty, parse(""));
    try std.testing.expectError(error.Empty, parse("   "));
    try std.testing.expectError(error.InvalidCount, parse("0d6"));
    try std.testing.expectError(error.InvalidSides, parse("1d0"));
    try std.testing.expectError(error.InvalidSides, parse("1d"));
    try std.testing.expectError(error.InvalidKeep, parse("1d6kh0"));
    try std.testing.expectError(error.InvalidKeep, parse("1d6kh2"));
    try std.testing.expectError(error.InvalidKeep, parse("2d6kh3"));
    try std.testing.expectError(error.TrailingInput, parse("1d20foo"));
    try std.testing.expectError(error.TrailingInput, parse("1d20 3"));
    try std.testing.expectError(error.UnexpectedEnd, parse("1d20+"));
    try std.testing.expectError(error.UnexpectedChar, parse("2d6++1"));
    try std.testing.expectError(error.TooManyDice, parse("101d6"));
    try std.testing.expectError(error.InvalidSides, parse("1d1001"));
}

test "evaluate is deterministic and applies keep and modifiers" {
    var rng_a = rng_mod.Rng.init(42);
    var rng_b = rng_mod.Rng.init(42);
    const expr = try parse("4d6kh3+2-1d4");
    const a = try evaluate(&rng_a, expr);
    const b = try evaluate(&rng_b, expr);
    try std.testing.expectEqual(a.total, b.total);

    var kept_sum: i32 = 0;
    var kept_n: u8 = 0;
    for (a.groups[0].faceSlice()) |face| {
        try std.testing.expect(face.value >= 1 and face.value <= 6);
        if (face.kept) {
            kept_sum += face.value;
            kept_n += 1;
        }
    }
    try std.testing.expectEqual(@as(u8, 3), kept_n);
    try std.testing.expectEqual(kept_sum + 2 - @as(i32, @intCast(a.groups[1].faces[0].value)), a.total);
}

test "format writes negative modifiers accurately" {
    const allocator = std.testing.allocator;
    const expr = try parse("2d6-3-1d4+2");
    const text = try format(allocator, expr);
    defer allocator.free(text);
    try std.testing.expectEqualStrings("2d6-3-1d4+2", text);

    const leading = try parse("-1d4+2");
    const leading_text = try format(allocator, leading);
    defer allocator.free(leading_text);
    try std.testing.expectEqualStrings("-1d4+2", leading_text);
}

test "whitespace is allowed between tokens" {
    const expr = try parse(" 2d6 + 3 ");
    try std.testing.expectEqual(@as(u8, 2), expr.len);
}
