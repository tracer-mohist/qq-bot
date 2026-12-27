//! Hierarchical GM tool tree.
//!
//! Namespaces: world/{location,npc,lore}, rules/{dice,check,status},
//! session/{task,crisis}. At most 7 children per level. Read-only lookups are
//! pure and replay-safe. State-proposing tools emit validated intents only.
//! packages/trpg-core decide + apply is the only commit path.

const std = @import("std");
const scene = @import("src/scene.zig");
const session_mod = @import("src/session.zig");
const world_mod = @import("src/world.zig");

pub const max_children: usize = 7;
pub const max_depth: usize = 3;

pub const ids = struct {
    pub const Namespace = enum { world, rules, session };
    pub const ToolKind = enum { lookup, propose };
    pub const ToolId = union(ids.Namespace) {
        world: world_tools.Leaf,
        rules: rules.Leaf,
        session: session_tools.Leaf,
    };
    pub const Args = union(ids.Namespace) {
        world: world_tools.Args,
        rules: rules.Args,
        session: session_tools.Args,
    };
};

pub const world_tools = struct {
    pub const Leaf = enum { location, npc, lore };
    pub const Args = union(Leaf) {
        location: struct { id: []const u8 },
        npc: struct { id: []const u8 },
        lore: struct { key: []const u8 },
    };
};

pub const rules = struct {
    pub const Leaf = enum { dice, check, status };
    pub const Args = union(Leaf) {
        dice: struct { expr: []const u8 },
        check: struct { actor: []const u8, expr: []const u8 },
        status: struct { actor: []const u8, name: []const u8 },
    };
};

pub const session_tools = struct {
    pub const Leaf = enum { task, crisis };
    pub const Args = union(Leaf) {
        task: struct { id: []const u8 },
        crisis: struct { id: []const u8 },
    };
};

pub const invoke = struct {
    pub const CallArgs = struct {
        id: []const u8 = "",
        key: []const u8 = "",
        actor: []const u8 = "",
        name: []const u8 = "",
        expr: []const u8 = "",
    };
    pub const LookupResult = struct {
        tool: ids.ToolId,
        found: bool,
        text: []const u8,
    };
    pub const LoreView = struct {
        key: []const u8,
        text: []const u8,
    };
    pub const Intent = struct {
        tool: ids.ToolId,
        actor: []const u8 = "",
        target: []const u8 = "",
        expr: []const u8 = "",
    };
    pub const ErrorKind = enum {
        unknown_name,
        bad_args,
        unknown_actor,
        invalid_expr,
    };
    pub const CallError = struct {
        kind: invoke.ErrorKind,
        message: []const u8,
    };
    pub const CallResult = union(enum) {
        lookup: invoke.LookupResult,
        intent: invoke.Intent,
        err: invoke.CallError,
    };
};

pub const graph = struct {
    pub const Node = struct {
        name: []const u8,
        children: []const graph.Node = &.{},
        tool: ?ids.ToolId = null,
    };
};

pub const Namespace = ids.Namespace;
pub const ToolId = ids.ToolId;
pub const ToolKind = ids.ToolKind;
pub const Args = ids.Args;
pub const CallArgs = invoke.CallArgs;
pub const LookupResult = invoke.LookupResult;
pub const LoreView = invoke.LoreView;
pub const Intent = invoke.Intent;
pub const ErrorKind = invoke.ErrorKind;
pub const CallError = invoke.CallError;
pub const CallResult = invoke.CallResult;
pub const Node = graph.Node;

pub const ToolError = error{
    UnknownTool,
    InvalidArgs,
    TooManyChildren,
    InvalidExpr,
    UnknownActor,
};

pub const tree: Node = .{
    .name = "root",
    .children = &.{
        .{
            .name = "world",
            .children = &.{
                .{ .name = "location", .tool = .{ .world = .location } },
                .{ .name = "npc", .tool = .{ .world = .npc } },
                .{ .name = "lore", .tool = .{ .world = .lore } },
            },
        },
        .{
            .name = "rules",
            .children = &.{
                .{ .name = "dice", .tool = .{ .rules = .dice } },
                .{ .name = "check", .tool = .{ .rules = .check } },
                .{ .name = "status", .tool = .{ .rules = .status } },
            },
        },
        .{
            .name = "session",
            .children = &.{
                .{ .name = "task", .tool = .{ .session = .task } },
                .{ .name = "crisis", .tool = .{ .session = .crisis } },
            },
        },
    },
};

pub fn kindOf(id: ToolId) ToolKind {
    return switch (id) {
        .world => .lookup,
        .rules => |leaf| switch (leaf) {
            .dice, .status => .lookup,
            .check => .propose,
        },
        .session => .propose,
    };
}

pub fn parseName(name: []const u8) ?ToolId {
    const slash = std.mem.indexOfScalar(u8, name, '/') orelse return null;
    const ns = name[0..slash];
    const leaf = name[slash + 1 ..];
    if (std.mem.eql(u8, ns, "world")) {
        if (std.mem.eql(u8, leaf, "location")) return .{ .world = .location };
        if (std.mem.eql(u8, leaf, "npc")) return .{ .world = .npc };
        if (std.mem.eql(u8, leaf, "lore")) return .{ .world = .lore };
        return null;
    }
    if (std.mem.eql(u8, ns, "rules")) {
        if (std.mem.eql(u8, leaf, "dice")) return .{ .rules = .dice };
        if (std.mem.eql(u8, leaf, "check")) return .{ .rules = .check };
        if (std.mem.eql(u8, leaf, "status")) return .{ .rules = .status };
        return null;
    }
    if (std.mem.eql(u8, ns, "session")) {
        if (std.mem.eql(u8, leaf, "task")) return .{ .session = .task };
        if (std.mem.eql(u8, leaf, "crisis")) return .{ .session = .crisis };
        return null;
    }
    return null;
}

pub fn validateTree(node: Node, depth: usize) ToolError!void {
    if (node.children.len > max_children) return error.TooManyChildren;
    if (depth > max_depth) return error.TooManyChildren;
    if (isDumpingName(node.name)) return error.InvalidArgs;
    for (node.children) |child| try validateTree(child, depth + 1);
}

/// Pure lookup. Does not mutate session state and is safe to replay.
pub fn lookup(session: *const session_mod.Session, args: Args) ToolError!LookupResult {
    return lookupWithLore(session, args, &.{});
}

pub fn lookupWithLore(
    session: *const session_mod.Session,
    args: Args,
    lore: []const LoreView,
) ToolError!LookupResult {
    return switch (args) {
        .world => |world_args| switch (world_args) {
            .location => |payload| lookupScene(session, payload.id),
            .npc => |payload| lookupNpc(session, payload.id),
            .lore => |payload| lookupLore(session, payload.key, lore),
        },
        .rules => |rules_args| switch (rules_args) {
            .dice => |payload| lookupDice(payload.expr),
            .status => |payload| lookupStatus(session, payload.actor, payload.name),
            .check => error.UnknownTool,
        },
        .session => error.UnknownTool,
    };
}

/// Replay returns the recorded lookup result and does not re-read live state.
pub fn replayLookup(recorded: LookupResult) LookupResult {
    return recorded;
}

/// Validate a proposing tool and emit an intent. Does not commit state.
pub fn propose(session: *const session_mod.Session, args: Args) ToolError!Intent {
    return switch (args) {
        .rules => |rules_args| switch (rules_args) {
            .check => |payload| {
                if (!session.narrative.queue.contains(payload.actor)) return error.UnknownActor;
                _ = world_mod.parseExpr(payload.expr) catch return error.InvalidExpr;
                return .{
                    .tool = .{ .rules = .check },
                    .actor = payload.actor,
                    .expr = payload.expr,
                };
            },
            .dice, .status => error.UnknownTool,
        },
        .session => |session_args| switch (session_args) {
            .task => |payload| {
                if (!scene.validId(payload.id)) return error.InvalidArgs;
                return .{ .tool = .{ .session = .task }, .target = payload.id };
            },
            .crisis => |payload| {
                if (!scene.validId(payload.id)) return error.InvalidArgs;
                return .{ .tool = .{ .session = .crisis }, .target = payload.id };
            },
        },
        .world => error.UnknownTool,
    };
}

/// Pi-style call: unknown names and bad arguments become error results.
pub fn call(session: *const session_mod.Session, name: []const u8, args: CallArgs) CallResult {
    const id = parseName(name) orelse return .{ .err = .{
        .kind = .unknown_name,
        .message = "unknown tool name",
    } };
    const typed = typedArgs(id, args) orelse return .{ .err = .{
        .kind = .bad_args,
        .message = "bad tool arguments",
    } };
    return switch (kindOf(id)) {
        .lookup => blk: {
            const result = lookup(session, typed) catch |err| break :blk callError(err);
            break :blk .{ .lookup = result };
        },
        .propose => blk: {
            const intent = propose(session, typed) catch |err| break :blk callError(err);
            break :blk .{ .intent = intent };
        },
    };
}

fn typedArgs(id: ToolId, args: CallArgs) ?Args {
    return switch (id) {
        .world => |leaf| switch (leaf) {
            .location => if (args.id.len == 0) null else .{ .world = .{ .location = .{ .id = args.id } } },
            .npc => if (args.id.len == 0) null else .{ .world = .{ .npc = .{ .id = args.id } } },
            .lore => if (args.key.len == 0) null else .{ .world = .{ .lore = .{ .key = args.key } } },
        },
        .rules => |leaf| switch (leaf) {
            .dice => if (args.expr.len == 0) null else .{ .rules = .{ .dice = .{ .expr = args.expr } } },
            .check => if (args.actor.len == 0 or args.expr.len == 0) null else .{
                .rules = .{ .check = .{ .actor = args.actor, .expr = args.expr } },
            },
            .status => if (args.actor.len == 0 or args.name.len == 0) null else .{
                .rules = .{ .status = .{ .actor = args.actor, .name = args.name } },
            },
        },
        .session => |leaf| switch (leaf) {
            .task => if (args.id.len == 0) null else .{ .session = .{ .task = .{ .id = args.id } } },
            .crisis => if (args.id.len == 0) null else .{ .session = .{ .crisis = .{ .id = args.id } } },
        },
    };
}

fn callError(err: ToolError) CallResult {
    return .{ .err = switch (err) {
        error.UnknownTool => .{ .kind = .unknown_name, .message = "unknown tool name" },
        error.InvalidArgs, error.TooManyChildren => .{ .kind = .bad_args, .message = "bad tool arguments" },
        error.UnknownActor => .{ .kind = .unknown_actor, .message = "unknown actor" },
        error.InvalidExpr => .{ .kind = .invalid_expr, .message = "invalid dice expression" },
    } };
}

fn lookupScene(session: *const session_mod.Session, id: []const u8) ToolError!LookupResult {
    if (!scene.validId(id)) return error.InvalidArgs;
    if (session.findSceneIndex(id)) |index| {
        return .{
            .tool = .{ .world = .location },
            .found = true,
            .text = session.narrative.scenes[index].title,
        };
    }
    return .{ .tool = .{ .world = .location }, .found = false, .text = "" };
}

fn lookupNpc(session: *const session_mod.Session, id: []const u8) ToolError!LookupResult {
    if (!scene.validId(id)) return error.InvalidArgs;
    for (session.currentScene().npcs) |npc| {
        if (std.mem.eql(u8, npc, id)) {
            return .{ .tool = .{ .world = .npc }, .found = true, .text = npc };
        }
    }
    return .{ .tool = .{ .world = .npc }, .found = false, .text = "" };
}

fn lookupLore(session: *const session_mod.Session, key: []const u8, lore: []const LoreView) ToolError!LookupResult {
    if (!scene.validId(key)) return error.InvalidArgs;
    for (lore) |view| {
        if (std.mem.eql(u8, view.key, key)) {
            return .{ .tool = .{ .world = .lore }, .found = true, .text = view.text };
        }
    }
    if (session.narrative.world.factValue(key)) |value| {
        if (!world_mod.visibleTo(
            factVisibility(session, key),
            factOwner(session, key),
            .gm,
        )) return .{ .tool = .{ .world = .lore }, .found = false, .text = "" };
        return .{ .tool = .{ .world = .lore }, .found = true, .text = value };
    }
    return .{ .tool = .{ .world = .lore }, .found = false, .text = "" };
}

fn lookupDice(expr: []const u8) ToolError!LookupResult {
    _ = world_mod.parseExpr(expr) catch return error.InvalidExpr;
    return .{ .tool = .{ .rules = .dice }, .found = true, .text = expr };
}

fn lookupStatus(session: *const session_mod.Session, actor: []const u8, name: []const u8) ToolError!LookupResult {
    if (!session.narrative.queue.contains(actor)) return error.UnknownActor;
    if (!scene.validId(name)) return error.InvalidArgs;
    if (session.narrative.world.statValue(actor, name) != null) {
        return .{ .tool = .{ .rules = .status }, .found = true, .text = name };
    }
    return .{ .tool = .{ .rules = .status }, .found = false, .text = "" };
}

fn factVisibility(session: *const session_mod.Session, key: []const u8) world_mod.Visibility {
    for (session.narrative.world.facts.items) |fact| {
        if (std.mem.eql(u8, fact.key, key)) return fact.visibility;
    }
    return .public;
}

fn isDumpingName(name: []const u8) bool {
    return std.mem.eql(u8, name, "utils") or
        std.mem.eql(u8, name, "util") or
        std.mem.eql(u8, name, "shared") or
        std.mem.eql(u8, name, "common") or
        std.mem.eql(u8, name, "helpers") or
        std.mem.eql(u8, name, "helper") or
        std.mem.eql(u8, name, "misc") or
        std.mem.eql(u8, name, "lib") or
        std.mem.eql(u8, name, "other");
}

fn factOwner(session: *const session_mod.Session, key: []const u8) ?[]const u8 {
    for (session.narrative.world.facts.items) |fact| {
        if (std.mem.eql(u8, fact.key, key)) return fact.owner;
    }
    return null;
}

test "tool tree stays within seven children and looks up purely" {
    try validateTree(tree, 0);
    const gpa = std.testing.allocator;
    var session = try session_mod.Session.init(gpa, .{
        .graph = session_mod.sampleGraph(),
        .channel = .c2c,
        .players = &.{.{ .id = "u1", .name = "Ada" }},
    });
    defer session.deinit();
    const loc = try lookup(&session, .{ .world = .{ .location = .{ .id = "gate" } } });
    try std.testing.expect(loc.found);
    const npc = try lookup(&session, .{ .world = .{ .npc = .{ .id = "guard" } } });
    try std.testing.expect(npc.found);
    const dice = try lookup(&session, .{ .rules = .{ .dice = .{ .expr = "1d100" } } });
    try std.testing.expect(dice.found);
    const intent = try propose(&session, .{ .rules = .{ .check = .{ .actor = "u1", .expr = "1d100" } } });
    try std.testing.expect(intent.tool == .rules);
    try std.testing.expectEqual(session_mod.Phase.lobby, session.phase());
    const recorded = replayLookup(loc);
    try std.testing.expectEqualStrings(loc.text, recorded.text);
    const lore = try lookupWithLore(&session, .{ .world = .{ .lore = .{ .key = "gate" } } }, &.{
        .{ .key = "gate", .text = "iron-gate" },
    });
    try std.testing.expectEqualStrings("iron-gate", lore.text);
    const too_many: Node = .{
        .name = "root",
        .children = &.{
            .{ .name = "a" }, .{ .name = "b" }, .{ .name = "c" }, .{ .name = "d" },
            .{ .name = "e" }, .{ .name = "f" }, .{ .name = "g" }, .{ .name = "h" },
        },
    };
    try std.testing.expectError(error.TooManyChildren, validateTree(too_many, 0));
}

test "unknown names and bad arguments become error results" {
    const gpa = std.testing.allocator;
    var session = try session_mod.Session.init(gpa, .{
        .graph = session_mod.sampleGraph(),
        .channel = .c2c,
        .players = &.{.{ .id = "u1", .name = "Ada" }},
    });
    defer session.deinit();

    const unknown = call(&session, "world/other", .{ .id = "gate" });
    try std.testing.expect(unknown == .err);
    try std.testing.expectEqual(ErrorKind.unknown_name, unknown.err.kind);

    const missing = call(&session, "world/location", .{});
    try std.testing.expect(missing == .err);
    try std.testing.expectEqual(ErrorKind.bad_args, missing.err.kind);

    const bad_dice = call(&session, "rules/dice", .{ .expr = "nope" });
    try std.testing.expect(bad_dice == .err);
    try std.testing.expectEqual(ErrorKind.invalid_expr, bad_dice.err.kind);

    const found = call(&session, "world/location", .{ .id = "gate" });
    try std.testing.expect(found == .lookup);
    try std.testing.expect(found.lookup.found);

    const proposed = call(&session, "rules/check", .{ .actor = "u1", .expr = "1d100" });
    try std.testing.expect(proposed == .intent);
    try std.testing.expectEqual(session_mod.Phase.lobby, session.phase());
    try std.testing.expectEqual(@as(usize, 0), session.narrative.rolls.items.len);
    try std.testing.expect(session.narrative.world.statValue("u1", "hp") == null);
}
