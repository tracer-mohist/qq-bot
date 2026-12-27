//! Built-in TRPG worlds, rulebook templates, and ready-to-run scenarios.
//!
//! Player-facing text lives in `content/`. `fixtures/` holds invalid documents
//! and lore-search cases for tests and downstream consumers.
//!
//! `packages/trpg-core` and `packages/narrative-engine` are not on this branch.
//! Schema types in `schema.zig` are local stand-ins until those packages land.
//! This package does not own the history tree, dice rolls, session store,
//! `tool_tree`, or deliberation. The app loads this data and injects views.

const std = @import("std");
const schema = @import("schema.zig");
const catalog = @import("catalog.zig");
const validate_mod = @import("validate.zig");
const lore = @import("lore.zig");
const lookup_mod = @import("lookup.zig");
const dice = @import("dice.zig");

pub const PlayMode = schema.PlayMode;
pub const Visibility = schema.Visibility;
pub const Advantage = schema.Advantage;
pub const EndingKind = schema.EndingKind;
pub const World = schema.World;
pub const Rulebook = schema.Rulebook;
pub const Scenario = schema.Scenario;
pub const Scene = schema.Scene;
pub const Ending = schema.Ending;
pub const LoreEntry = schema.LoreEntry;
pub const LoreHit = lore.Hit;
pub const SearchOptions = lore.Options;
pub const Reader = lookup_mod.Reader;
pub const WorldView = lookup_mod.WorldView;
pub const LocationView = lookup_mod.LocationView;
pub const NpcView = lookup_mod.NpcView;
pub const LoreView = lookup_mod.LoreView;
pub const DiceExpr = dice.Expr;
pub const ScenarioId = catalog.ScenarioId;
pub const RulebookId = catalog.RulebookId;
pub const ValidateError = validate_mod.Error;

pub const world = catalog.world_data;
pub const scenarios = catalog.scenarios;
pub const rulebooks = catalog.rulebooks;

pub const scenario = catalog.scenario;
pub const scenarioByName = catalog.scenarioByName;
pub const rulebook = catalog.rulebook;
pub const rulebookByName = catalog.rulebookByName;
pub const parseDice = dice.parse;
pub const formatDice = dice.format;
pub const lookupWorld = lookup_mod.world;
pub const lookupLocation = lookup_mod.location;
pub const lookupNpc = lookup_mod.npc;
pub const lookupLore = lookup_mod.lore;
pub const lookupWorldOf = lookup_mod.worldOf;
pub const lookupLocationOf = lookup_mod.locationOf;
pub const lookupNpcOf = lookup_mod.npcOf;
pub const lookupLoreOf = lookup_mod.loreOf;
pub const searchWorldLore = lookup_mod.searchLore;

pub fn validatePack() ValidateError!void {
    return catalog.validatePack();
}

pub fn searchLore(
    allocator: std.mem.Allocator,
    query: []const u8,
    options: SearchOptions,
) std.mem.Allocator.Error![]LoreHit {
    return lore.search(allocator, catalog.world_data, query, options);
}

pub fn parseScenario(
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    source: [:0]const u8,
) error{ OutOfMemory, ParseZon }!schema.Scenario {
    var diagnostics: std.zon.parse.Diagnostics = undefined;
    return std.zon.parse.fromSlice(schema.Scenario, .{
        .gpa = gpa,
        .arena = arena,
        .source = source,
        .diagnostics = &diagnostics,
    });
}

test {
    _ = schema;
    _ = catalog;
    _ = validate_mod;
    _ = lore;
    _ = lookup_mod;
    _ = dice;
}

test "c2c and group scenarios are ready to run" {
    try validatePack();

    const solo = scenario(.night_ferry);
    try std.testing.expectEqualStrings("night-ferry", solo.id);
    try std.testing.expect(solo.mode == .c2c);
    try std.testing.expectEqual(@as(u8, 1), solo.min_players);
    try std.testing.expectEqual(@as(u8, 80), solo.action_limit_chars);
    try std.testing.expectEqual(@as(u16, 60), solo.collect_timeout_s);
    try std.testing.expect(solo.scenes.len >= 4);
    try std.testing.expect(solo.endings.len >= 2);

    const party = scenario(.lantern_watch);
    try std.testing.expectEqualStrings("lantern-watch", party.id);
    try std.testing.expect(party.mode == .group);
    try std.testing.expect(party.min_players >= 2);
    try std.testing.expect(party.max_players >= party.min_players);
    try std.testing.expect(party.crises.len >= 1);
}

test "rulebooks declare six attributes and core resources" {
    const book = rulebook(.qq_d100);
    try std.testing.expectEqual(@as(usize, 6), book.attributes.len);
    try std.testing.expectEqualStrings("1d100", book.check.die);
    try std.testing.expect(book.check.advantage_keep == .lower);
    try std.testing.expect(book.check.disadvantage_keep == .higher);
    try std.testing.expectEqual(@as(u8, 1), book.dying_rounds);

    const party = rulebook(.qq_d100_party);
    try std.testing.expectEqual(@as(usize, 6), party.attributes.len);
}

test "tool-tree lookups return world location npc and lore views" {
    try std.testing.expectEqualStrings("river-lanterns", lookupWorld().id);
    try std.testing.expect(lookupLocation("lantern-watch", "gate", .public) != null);
    try std.testing.expect(lookupNpc("lantern-keeper", .player).?.hidden_notes == null);
    try std.testing.expect(lookupLore("lantern-festival", .public) != null);
}

test "lore search finds public entries and hides secret notes" {
    const allocator = std.testing.allocator;

    const public_hits = try searchLore(allocator, "渡船", .{});
    defer allocator.free(public_hits);
    try std.testing.expect(public_hits.len >= 1);
    try std.testing.expectEqualStrings("night-ferry-route", public_hits[0].id);

    const hidden_blocked = try searchLore(allocator, "沈青失踪", .{});
    defer allocator.free(hidden_blocked);
    for (hidden_blocked) |hit| {
        try std.testing.expect(hit.visibility == .public);
    }

    const hidden_open = try searchLore(allocator, "沈青失踪", .{ .include_gm = true });
    defer allocator.free(hidden_open);
    var saw_gm = false;
    for (hidden_open) |hit| {
        if (hit.visibility == .gm) saw_gm = true;
    }
    try std.testing.expect(saw_gm);

    const empty = try searchLore(allocator, "   ", .{});
    defer allocator.free(empty);
    try std.testing.expectEqual(@as(usize, 0), empty.len);
}

test "fixtures reject dangling references and unreachable endings" {
    const allocator = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try expectFixtureInvalid(allocator, arena, "fixtures/invalid-dangling-exit.zon", error.MissingScene);
    try expectFixtureInvalid(allocator, arena, "fixtures/invalid-unreachable-ending.zon", error.UnreachableEnding);
}

test "lore query fixture matches expected ids" {
    const allocator = std.testing.allocator;
    const source = try readPackageFile(allocator, "fixtures/lore-queries.zon");
    defer allocator.free(source);
    const source_z = try allocator.dupeSentinel(u8, source, 0);
    defer allocator.free(source_z);

    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const Fixture = struct {
        cases: []const struct {
            query: []const u8,
            include_gm: bool,
            expect_id: []const u8,
        },
    };
    var diagnostics: std.zon.parse.Diagnostics = undefined;
    const fixture = try std.zon.parse.fromSlice(Fixture, .{
        .gpa = allocator,
        .arena = arena_state.allocator(),
        .source = source_z,
        .diagnostics = &diagnostics,
    });

    for (fixture.cases) |case| {
        const hits = try searchLore(allocator, case.query, .{ .include_gm = case.include_gm });
        defer allocator.free(hits);
        try std.testing.expect(hits.len >= 1);
        try std.testing.expectEqualStrings(case.expect_id, hits[0].id);
    }
}

fn expectFixtureInvalid(
    allocator: std.mem.Allocator,
    arena: std.mem.Allocator,
    path: []const u8,
    expected: ValidateError,
) !void {
    const source = try readPackageFile(allocator, path);
    defer allocator.free(source);
    const source_z = try allocator.dupeSentinel(u8, source, 0);
    defer allocator.free(source_z);
    const parsed = try parseScenario(allocator, arena, source_z);
    try std.testing.expectError(expected, validate_mod.scenario(parsed, catalog.world_data, &catalog.rulebooks));
}

fn readPackageFile(allocator: std.mem.Allocator, rel_path: []const u8) ![]u8 {
    const io = std.testing.io;
    var root = try openPackageRoot(io);
    defer root.close(io);
    return root.readFileAlloc(io, rel_path, allocator, .limited(1024 * 1024));
}

fn openPackageRoot(io: std.Io) !std.Io.Dir {
    const src_dir = std.fs.path.dirname(@src().file) orelse ".";
    if (std.fs.path.dirname(src_dir)) |package_root| {
        if (try openIfPresent(io, package_root)) |dir| return dir;
    }
    if (try openIfPresent(io, "packages/scenario-pack")) |dir| return dir;
    return std.Io.Dir.cwd().openDir(io, ".", .{});
}

fn openIfPresent(io: std.Io, dir_path: []const u8) !?std.Io.Dir {
    if (std.fs.path.isAbsolute(dir_path)) {
        return std.Io.Dir.openDirAbsolute(io, dir_path, .{}) catch |err| switch (err) {
            error.FileNotFound => null,
            else => |e| e,
        };
    }
    return std.Io.Dir.cwd().openDir(io, dir_path, .{}) catch |err| switch (err) {
        error.FileNotFound => null,
        else => |e| e,
    };
}
