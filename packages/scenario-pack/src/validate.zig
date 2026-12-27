//! Reference, dice, play-mode, and reachable-ending checks for pack data.

const std = @import("std");
const schema = @import("schema.zig");
const dice = @import("dice.zig");

pub const Error = error{
    EmptyId,
    DuplicateId,
    MissingWorld,
    MissingRulebook,
    MissingScene,
    MissingEnding,
    MissingCheck,
    MissingTask,
    MissingCrisis,
    MissingNpc,
    MissingItem,
    MissingLore,
    MissingEffect,
    MissingAttribute,
    MissingResource,
    UnreachableEnding,
    UnreachableScene,
    InvalidPlayMode,
    InvalidRulebook,
    InvalidDice,
    InvalidScene,
    TooManyScenes,
    CrisisNotDeclared,
};

const max_scenes = 32;

pub fn rulebook(book: schema.Rulebook) Error!void {
    try requireId(book.id);
    _ = dice.parse(book.check.die) catch return error.InvalidDice;
    _ = dice.parse(book.growth.die) catch return error.InvalidDice;
    if (book.attributes.len != 6) return error.InvalidRulebook;
    if (book.dying_rounds != 1) return error.InvalidRulebook;

    try uniqueField(schema.AttributeDef, book.attributes);
    try uniqueField(schema.ResourceDef, book.resources);
    try uniqueField(schema.ConditionDef, book.conditions);

    if (!hasResource(book, "hp")) return error.MissingResource;
    if (!hasResource(book, "san")) return error.MissingResource;
    if (!hasResource(book, "exp")) return error.MissingResource;
    if (!hasResource(book, "luck")) return error.MissingResource;
    if (!hasResource(book, book.pressure.resource_id)) return error.MissingResource;
    if (book.pressure.per_round == 0) return error.InvalidRulebook;

    for (book.attributes) |attr| {
        if (attr.min == 0 or attr.max < attr.min) return error.InvalidRulebook;
    }
}

pub fn world(data: schema.World) Error!void {
    try requireId(data.id);
    try uniqueField(schema.LoreEntry, data.lore);
    try uniqueField(schema.NpcDef, data.npcs);
    try uniqueField(schema.ItemDef, data.items);
    try uniqueField(schema.EffectDef, data.effects);

    for (data.lore) |entry| {
        try requireId(entry.id);
        if (entry.title.len == 0 or entry.body.len == 0) return error.EmptyId;
    }
    for (data.npcs) |npc| {
        try requireId(npc.id);
        if (npc.race.len == 0 or npc.tier == 0) return error.InvalidRulebook;
    }
    for (data.items) |item| {
        try requireId(item.id);
        if (item.durability == 0) return error.InvalidRulebook;
        for (item.effect_ids) |effect_id| {
            if (!hasEffect(data, effect_id)) return error.MissingEffect;
        }
    }
    for (data.effects) |effect| {
        try requireId(effect.id);
    }
}

pub fn scenario(
    data: schema.Scenario,
    pack_world: schema.World,
    books: []const schema.Rulebook,
) Error!void {
    try requireId(data.id);
    if (!std.mem.eql(u8, data.world_id, pack_world.id)) return error.MissingWorld;

    const book = findRulebook(books, data.rulebook_id) orelse return error.MissingRulebook;
    try rulebook(book);

    switch (data.mode) {
        .c2c => if (data.min_players != 1 or data.max_players != 1) return error.InvalidPlayMode,
        .group => if (data.min_players < 2 or data.max_players < data.min_players) return error.InvalidPlayMode,
    }
    if (data.action_limit_chars != 80 or data.collect_timeout_s != 60) return error.InvalidPlayMode;
    if (data.scenes.len == 0 or data.scenes.len > max_scenes) return error.TooManyScenes;
    if (data.endings.len == 0) return error.MissingEnding;

    try uniqueField(schema.Scene, data.scenes);
    try uniqueField(schema.CheckDef, data.checks);
    try uniqueField(schema.TaskDef, data.tasks);
    try uniqueField(schema.CrisisDef, data.crises);
    try uniqueField(schema.Ending, data.endings);
    try uniqueField(schema.FallbackLine, data.fallback_narration);

    if (findScene(data, data.start_scene) == null) return error.MissingScene;

    for (data.checks) |check| {
        if (!hasAttribute(book, check.attribute_id)) return error.MissingAttribute;
    }
    for (data.crises) |crisis| {
        if (findScene(data, crisis.declared_in) == null) return error.MissingScene;
    }

    for (data.scenes) |scene| {
        try validateScene(data, pack_world, scene);
    }

    try reachable(data);
}

pub fn pack(
    pack_world: schema.World,
    books: []const schema.Rulebook,
    scenarios: []const schema.Scenario,
) Error!void {
    try world(pack_world);
    if (books.len == 0 or scenarios.len < 2) return error.InvalidRulebook;
    for (books) |book| try rulebook(book);

    var saw_c2c = false;
    var saw_group = false;
    try uniqueField(schema.Rulebook, books);
    // Scenario ids must be unique across the pack.
    for (scenarios, 0..) |item, i| {
        try requireId(item.id);
        for (scenarios[0..i]) |prior| {
            if (std.mem.eql(u8, prior.id, item.id)) return error.DuplicateId;
        }
        try scenario(item, pack_world, books);
        switch (item.mode) {
            .c2c => saw_c2c = true,
            .group => saw_group = true,
        }
    }
    if (!saw_c2c or !saw_group) return error.InvalidPlayMode;

    for (pack_world.effects) |effect| {
        const book = books[0];
        if (!hasResource(book, effect.resource_id)) return error.MissingResource;
    }
}

fn validateScene(data: schema.Scenario, pack_world: schema.World, scene: schema.Scene) Error!void {
    try requireId(scene.id);
    if (scene.title.len == 0 or scene.body.len == 0) return error.InvalidScene;

    for (scene.npc_ids) |id| {
        if (!hasNpc(pack_world, id)) return error.MissingNpc;
    }
    for (scene.item_ids) |id| {
        if (!hasItem(pack_world, id)) return error.MissingItem;
    }
    for (scene.lore_ids) |id| {
        if (!hasLore(pack_world, id)) return error.MissingLore;
    }

    if (scene.ending_id) |ending_id| {
        if (scene.exits.len != 0) return error.InvalidScene;
        if (findEnding(data, ending_id) == null) return error.MissingEnding;
        return;
    }
    if (scene.exits.len == 0) return error.InvalidScene;

    for (scene.exits) |exit| {
        try requireId(exit.action);
        if (findScene(data, exit.to) == null) return error.MissingScene;
        if (exit.requires_check) |check_id| {
            if (findCheck(data, check_id) == null) return error.MissingCheck;
        }
        if (exit.requires_item) |item_id| {
            if (!hasItem(pack_world, item_id)) return error.MissingItem;
        }
        if (exit.sets_task) |task_id| {
            if (findTask(data, task_id) == null) return error.MissingTask;
        }
        if (exit.declares_crisis) |crisis_id| {
            const crisis = findCrisis(data, crisis_id) orelse return error.MissingCrisis;
            if (!std.mem.eql(u8, crisis.declared_in, scene.id)) return error.CrisisNotDeclared;
        }
    }
}

fn reachable(data: schema.Scenario) Error!void {
    var seen: [max_scenes]bool = @splat(false);
    var queue: [max_scenes]usize = undefined;
    var head: usize = 0;
    var tail: usize = 0;

    const start = sceneIndex(data, data.start_scene) orelse return error.MissingScene;
    seen[start] = true;
    queue[tail] = start;
    tail += 1;

    while (head < tail) {
        const index = queue[head];
        head += 1;
        for (data.scenes[index].exits) |exit| {
            const next = sceneIndex(data, exit.to) orelse return error.MissingScene;
            if (seen[next]) continue;
            seen[next] = true;
            queue[tail] = next;
            tail += 1;
        }
    }

    for (data.scenes, 0..) |scene, i| {
        if (!seen[i]) return error.UnreachableScene;
        _ = scene;
    }

    for (data.endings) |ending| {
        var found = false;
        for (data.scenes, 0..) |scene, i| {
            if (!seen[i]) continue;
            if (scene.ending_id) |ending_id| {
                if (std.mem.eql(u8, ending_id, ending.id)) found = true;
            }
        }
        if (!found) return error.UnreachableEnding;
    }
}

fn uniqueField(comptime T: type, items: []const T) Error!void {
    for (items, 0..) |item, i| {
        try requireId(item.id);
        for (items[0..i]) |prior| {
            if (std.mem.eql(u8, prior.id, item.id)) return error.DuplicateId;
        }
    }
}

fn requireId(id: []const u8) Error!void {
    if (id.len == 0) return error.EmptyId;
}

fn findRulebook(books: []const schema.Rulebook, id: []const u8) ?schema.Rulebook {
    for (books) |book| {
        if (std.mem.eql(u8, book.id, id)) return book;
    }
    return null;
}

fn findScene(data: schema.Scenario, id: []const u8) ?schema.Scene {
    for (data.scenes) |scene| {
        if (std.mem.eql(u8, scene.id, id)) return scene;
    }
    return null;
}

fn sceneIndex(data: schema.Scenario, id: []const u8) ?usize {
    for (data.scenes, 0..) |scene, i| {
        if (std.mem.eql(u8, scene.id, id)) return i;
    }
    return null;
}

fn findEnding(data: schema.Scenario, id: []const u8) ?schema.Ending {
    for (data.endings) |ending| {
        if (std.mem.eql(u8, ending.id, id)) return ending;
    }
    return null;
}

fn findCheck(data: schema.Scenario, id: []const u8) ?schema.CheckDef {
    for (data.checks) |check| {
        if (std.mem.eql(u8, check.id, id)) return check;
    }
    return null;
}

fn findTask(data: schema.Scenario, id: []const u8) ?schema.TaskDef {
    for (data.tasks) |task| {
        if (std.mem.eql(u8, task.id, id)) return task;
    }
    return null;
}

fn findCrisis(data: schema.Scenario, id: []const u8) ?schema.CrisisDef {
    for (data.crises) |crisis| {
        if (std.mem.eql(u8, crisis.id, id)) return crisis;
    }
    return null;
}

fn hasAttribute(book: schema.Rulebook, id: []const u8) bool {
    for (book.attributes) |attr| {
        if (std.mem.eql(u8, attr.id, id)) return true;
    }
    return false;
}

fn hasResource(book: schema.Rulebook, id: []const u8) bool {
    for (book.resources) |resource| {
        if (std.mem.eql(u8, resource.id, id)) return true;
    }
    return false;
}

fn hasNpc(pack_world: schema.World, id: []const u8) bool {
    for (pack_world.npcs) |npc| {
        if (std.mem.eql(u8, npc.id, id)) return true;
    }
    return false;
}

fn hasItem(pack_world: schema.World, id: []const u8) bool {
    for (pack_world.items) |item| {
        if (std.mem.eql(u8, item.id, id)) return true;
    }
    return false;
}

fn hasLore(pack_world: schema.World, id: []const u8) bool {
    for (pack_world.lore) |entry| {
        if (std.mem.eql(u8, entry.id, id)) return true;
    }
    return false;
}

fn hasEffect(pack_world: schema.World, id: []const u8) bool {
    for (pack_world.effects) |effect| {
        if (std.mem.eql(u8, effect.id, id)) return true;
    }
    return false;
}
