//! Local TRPG, scenario, and narrative adapters.
//!
//! These mocks stand in for `packages/trpg-core`, `packages/scenario-pack`,
//! and `packages/narrative-engine` until those packages land. The app talks
//! only through the ports in `ports.zig`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const ports = @import("../ports.zig");

pub const Mock = struct {
    pub fn engines(self: *Mock) ports.Engines {
        return .{
            .trpg = .{ .ptr = self, .rollFn = roll },
            .scenarios = .{
                .ptr = self,
                .startSceneFn = startScene,
                .knownFn = known,
            },
            .narrative = .{ .ptr = self, .advanceFn = advance },
        };
    }
};

fn known(_: *anyopaque, scenario_id: []const u8) bool {
    return std.mem.eql(u8, scenario_id, "lantern") or scenario_id.len == 0;
}

fn startScene(_: *anyopaque, scenario_id: []const u8) ?[]const u8 {
    if (scenario_id.len == 0 or std.mem.eql(u8, scenario_id, "lantern")) return "gate";
    return null;
}

fn roll(_: *anyopaque, allocator: Allocator, expr: []const u8) Allocator.Error![]u8 {
    const parsed = parseDice(expr) orelse {
        return std.fmt.allocPrint(allocator, "invalid dice", .{});
    };
    var total: u32 = 0;
    var i: u32 = 0;
    while (i < parsed.count) : (i += 1) {
        total += (i % parsed.sides) + 1;
    }
    return std.fmt.allocPrint(allocator, "{d}d{d}={d}", .{ parsed.count, parsed.sides, total });
}

fn advance(_: *anyopaque, allocator: Allocator, request: ports.NarrativeRequest) Allocator.Error!ports.NarrativeResult {
    const next = nextScene(request.scene_id, request.player_text);
    const reply = if (request.last_roll.len > 0)
        try std.fmt.allocPrint(allocator, "[{s}] {s} ({s})", .{ next, sceneText(next), request.last_roll })
    else
        try std.fmt.allocPrint(allocator, "[{s}] {s}", .{ next, sceneText(next) });
    return .{
        .scene_id = try allocator.dupe(u8, next),
        .reply = reply,
    };
}

fn nextScene(scene_id: []const u8, player_text: []const u8) []const u8 {
    if (containsIgnoreCase(player_text, "hall") or std.mem.eql(u8, scene_id, "gate")) {
        if (containsIgnoreCase(player_text, "enter") or containsIgnoreCase(player_text, "hall") or std.mem.eql(u8, scene_id, "gate")) {
            if (!std.mem.eql(u8, scene_id, "shrine")) return "hall";
        }
    }
    if (std.mem.eql(u8, scene_id, "hall") or containsIgnoreCase(player_text, "shrine")) return "shrine";
    if (std.mem.eql(u8, scene_id, "shrine")) return "shrine";
    return "gate";
}

fn sceneText(scene_id: []const u8) []const u8 {
    if (std.mem.eql(u8, scene_id, "hall")) return "The hall is quiet.";
    if (std.mem.eql(u8, scene_id, "shrine")) return "A lantern waits here.";
    return "A stone gate stands ahead.";
}

const Dice = struct { count: u32, sides: u32 };

fn parseDice(expr_raw: []const u8) ?Dice {
    const expr = std.mem.trim(u8, expr_raw, " \t");
    if (expr.len == 0) return .{ .count = 1, .sides = 20 };
    const d_index = std.mem.indexOfScalar(u8, expr, 'd') orelse std.mem.indexOfScalar(u8, expr, 'D') orelse return null;
    const rest = expr[d_index + 1 ..];
    var split_at: usize = 0;
    while (split_at < rest.len and std.ascii.isDigit(rest[split_at])) split_at += 1;
    if (split_at == 0 or split_at != rest.len) return null;
    const count = if (d_index == 0) 1 else std.fmt.parseInt(u32, expr[0..d_index], 10) catch return null;
    const sides = std.fmt.parseInt(u32, rest, 10) catch return null;
    if (count == 0 or count > 20 or sides < 2 or sides > 100) return null;
    return .{ .count = count, .sides = sides };
}

fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0 or haystack.len < needle.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return true;
    }
    return false;
}

test "mock dice and scenario start" {
    var mock = Mock{};
    const engines = mock.engines();
    try std.testing.expect(engines.scenarios.known("lantern"));
    try std.testing.expectEqualStrings("gate", engines.scenarios.startScene("lantern").?);
    const rolled = try engines.trpg.roll(std.testing.allocator, "2d6");
    defer std.testing.allocator.free(rolled);
    try std.testing.expectEqualStrings("2d6=3", rolled);
}

test "narrative advances from the gate" {
    var mock = Mock{};
    const engines = mock.engines();
    var result = try engines.narrative.advance(std.testing.allocator, .{
        .scenario_id = "lantern",
        .scene_id = "gate",
        .player_text = "enter",
    });
    defer result.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("hall", result.scene_id);
}
