//! Strict dice-expression parser used to validate scenario and rulebook data.
//! Evaluation, advantage polarity, and runtime rolls belong to `trpg-core`.

const std = @import("std");

pub const Error = error{InvalidDice};

pub const Expr = struct {
    count: u16,
    sides: u16,
    modifier: i16,
};

/// Parse `NdM`, `NdM+K`, or `NdM-K`. A leading count may be omitted (`d100`).
/// Trailing garbage, empty input, zero counts, and zero sides are rejected.
pub fn parse(expr: []const u8) Error!Expr {
    if (expr.len == 0) return error.InvalidDice;

    var i: usize = 0;
    var count: u16 = 1;
    if (expr[0] != 'd' and expr[0] != 'D') {
        const count_end = scanDigits(expr, 0) orelse return error.InvalidDice;
        count = parseU16(expr[0..count_end]) orelse return error.InvalidDice;
        i = count_end;
    }
    if (i >= expr.len or (expr[i] != 'd' and expr[i] != 'D')) return error.InvalidDice;
    i += 1;

    const sides_end = scanDigits(expr, i) orelse return error.InvalidDice;
    const sides = parseU16(expr[i..sides_end]) orelse return error.InvalidDice;
    i = sides_end;

    var modifier: i16 = 0;
    if (i < expr.len) {
        const sign: i16 = switch (expr[i]) {
            '+' => 1,
            '-' => -1,
            else => return error.InvalidDice,
        };
        i += 1;
        const mod_end = scanDigits(expr, i) orelse return error.InvalidDice;
        const magnitude = parseU16(expr[i..mod_end]) orelse return error.InvalidDice;
        if (magnitude > std.math.maxInt(i16)) return error.InvalidDice;
        modifier = sign * @as(i16, @intCast(magnitude));
        i = mod_end;
    }

    if (i != expr.len) return error.InvalidDice;
    if (count == 0 or sides == 0) return error.InvalidDice;
    return .{ .count = count, .sides = sides, .modifier = modifier };
}

/// Format an expression with an accurate negative modifier (`1d100-5`).
pub fn format(expr: Expr, buf: []u8) Error![]const u8 {
    if (expr.modifier < 0) {
        return std.fmt.bufPrint(buf, "{d}d{d}{d}", .{ expr.count, expr.sides, expr.modifier }) catch return error.InvalidDice;
    }
    if (expr.modifier > 0) {
        return std.fmt.bufPrint(buf, "{d}d{d}+{d}", .{ expr.count, expr.sides, expr.modifier }) catch return error.InvalidDice;
    }
    return std.fmt.bufPrint(buf, "{d}d{d}", .{ expr.count, expr.sides }) catch return error.InvalidDice;
}

fn scanDigits(expr: []const u8, start: usize) ?usize {
    var i = start;
    if (i >= expr.len or !std.ascii.isDigit(expr[i])) return null;
    while (i < expr.len and std.ascii.isDigit(expr[i])) : (i += 1) {}
    return i;
}

fn parseU16(digits: []const u8) ?u16 {
    return std.fmt.parseInt(u16, digits, 10) catch null;
}

test "parse accepts compact and modified expressions" {
    const plain = try parse("1d100");
    try std.testing.expectEqual(@as(u16, 1), plain.count);
    try std.testing.expectEqual(@as(u16, 100), plain.sides);
    try std.testing.expectEqual(@as(i16, 0), plain.modifier);

    const omitted = try parse("d20");
    try std.testing.expectEqual(@as(u16, 1), omitted.count);
    try std.testing.expectEqual(@as(u16, 20), omitted.sides);

    const plus = try parse("2d6+1");
    try std.testing.expectEqual(@as(i16, 1), plus.modifier);

    const minus = try parse("1d100-5");
    try std.testing.expectEqual(@as(i16, -5), minus.modifier);
}

test "parse rejects trailing garbage and empty input" {
    try std.testing.expectError(error.InvalidDice, parse(""));
    try std.testing.expectError(error.InvalidDice, parse("1d100 "));
    try std.testing.expectError(error.InvalidDice, parse("1d100+2x"));
    try std.testing.expectError(error.InvalidDice, parse("1d100+"));
    try std.testing.expectError(error.InvalidDice, parse("1d100++1"));
    try std.testing.expectError(error.InvalidDice, parse("0d6"));
    try std.testing.expectError(error.InvalidDice, parse("1d0"));
    try std.testing.expectError(error.InvalidDice, parse("d"));
}

test "format writes a signed modifier without a plus on negatives" {
    var buf: [32]u8 = undefined;
    try std.testing.expectEqualStrings("1d100-5", try format(.{ .count = 1, .sides = 100, .modifier = -5 }, &buf));
    try std.testing.expectEqualStrings("2d6+1", try format(.{ .count = 2, .sides = 6, .modifier = 1 }, &buf));
    try std.testing.expectEqualStrings("1d20", try format(.{ .count = 1, .sides = 20, .modifier = 0 }, &buf));
}
