//! Built-in world, rulebook, and scenario catalog.
//!
//! Content files live under `content/` and are registered as anonymous imports
//! by `build.zig`. Shape is checked at compile time by `@import` into schema
//! types. References and reachable endings are checked at compile time and
//! again in tests.

const std = @import("std");
const schema = @import("schema.zig");
const validate = @import("validate.zig");

pub const world_data: schema.World = @import("content/worlds/river-lanterns.zon");
pub const rulebook_d100: schema.Rulebook = @import("content/rulebooks/qq-d100.zon");
pub const rulebook_party: schema.Rulebook = @import("content/rulebooks/qq-d100-party.zon");
pub const night_ferry: schema.Scenario = @import("content/scenarios/night-ferry.zon");
pub const lantern_watch: schema.Scenario = @import("content/scenarios/lantern-watch.zon");

pub const rulebooks = [_]schema.Rulebook{ rulebook_d100, rulebook_party };
pub const scenarios = [_]schema.Scenario{ night_ferry, lantern_watch };

pub const ScenarioId = enum {
    night_ferry,
    lantern_watch,
};

pub const RulebookId = enum {
    qq_d100,
    qq_d100_party,
};

pub fn scenario(id: ScenarioId) schema.Scenario {
    return switch (id) {
        .night_ferry => night_ferry,
        .lantern_watch => lantern_watch,
    };
}

pub fn scenarioByName(name: []const u8) ?schema.Scenario {
    inline for (scenarios) |item| {
        if (std.mem.eql(u8, item.id, name)) return item;
    }
    return null;
}

pub fn rulebook(id: RulebookId) schema.Rulebook {
    return switch (id) {
        .qq_d100 => rulebook_d100,
        .qq_d100_party => rulebook_party,
    };
}

pub fn rulebookByName(name: []const u8) ?schema.Rulebook {
    inline for (rulebooks) |item| {
        if (std.mem.eql(u8, item.id, name)) return item;
    }
    return null;
}

pub fn validatePack() validate.Error!void {
    try validate.pack(world_data, &rulebooks, &scenarios);
}

comptime {
    @setEvalBranchQuota(400_000);
    validatePack() catch |err| {
        @compileError("scenario-pack content failed validation: " ++ @errorName(err));
    };
}

test "built-in pack validates" {
    try validatePack();
}

test "catalog ids stay aligned with content" {
    try std.testing.expectEqualStrings("river-lanterns", world_data.id);
    try std.testing.expectEqualStrings("night-ferry", night_ferry.id);
    try std.testing.expectEqualStrings("lantern-watch", lantern_watch.id);
    try std.testing.expect(night_ferry.mode == .c2c);
    try std.testing.expect(lantern_watch.mode == .group);
    try std.testing.expectEqual(@as(u8, 1), night_ferry.max_players);
    try std.testing.expect(lantern_watch.min_players >= 2);
}
