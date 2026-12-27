//! Single timer scheduler for durable turn deadlines.
//!
//! Stale generations and duplicate firings are ignored.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Timer = struct {
    id: u64,
    host_key: []u8,
    fire_at_ms: i64,
    generation: u32,
    round_id: u32,
    fired: bool = false,
};

pub const Scheduler = struct {
    allocator: Allocator,
    timers: std.ArrayList(Timer) = .empty,
    next_id: u64 = 1,

    pub fn init(allocator: Allocator) Scheduler {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *Scheduler) void {
        for (self.timers.items) |timer| self.allocator.free(timer.host_key);
        self.timers.deinit(self.allocator);
        self.* = undefined;
    }

    pub fn arm(self: *Scheduler, host_key: []const u8, fire_at_ms: i64, round_id: u32) Allocator.Error!u64 {
        for (self.timers.items) |*timer| {
            if (std.mem.eql(u8, timer.host_key, host_key) and timer.round_id == round_id and !timer.fired) {
                timer.generation += 1;
                timer.fire_at_ms = fire_at_ms;
                return timer.id;
            }
        }
        const id = self.next_id;
        self.next_id += 1;
        try self.timers.append(self.allocator, .{
            .id = id,
            .host_key = try self.allocator.dupe(u8, host_key),
            .fire_at_ms = fire_at_ms,
            .generation = 1,
            .round_id = round_id,
        });
        return id;
    }

    pub fn cancel(self: *Scheduler, host_key: []const u8, round_id: u32) void {
        for (self.timers.items) |*timer| {
            if (std.mem.eql(u8, timer.host_key, host_key) and timer.round_id == round_id) {
                timer.fired = true;
                timer.generation += 1;
            }
        }
    }

    pub fn due(self: *Scheduler, now_ms: i64) ?Timer {
        var best: ?usize = null;
        for (self.timers.items, 0..) |timer, i| {
            if (timer.fired or timer.fire_at_ms > now_ms) continue;
            if (best == null or timer.fire_at_ms < self.timers.items[best.?].fire_at_ms) best = i;
        }
        const index = best orelse return null;
        self.timers.items[index].fired = true;
        return self.timers.items[index];
    }

    pub fn encode(self: *Scheduler, allocator: Allocator) Allocator.Error![]u8 {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(allocator);
        try out.print(allocator, "N {d}\n", .{self.next_id});
        for (self.timers.items) |timer| {
            try out.print(allocator, "T {d} {d} {d} {d} {d} {s}\n", .{
                timer.id,
                timer.fire_at_ms,
                timer.generation,
                timer.round_id,
                @intFromBool(timer.fired),
                timer.host_key,
            });
        }
        return out.toOwnedSlice(allocator);
    }

    pub fn load(self: *Scheduler, bytes: []const u8) Allocator.Error!void {
        var lines = std.mem.splitScalar(u8, bytes, '\n');
        while (lines.next()) |line| {
            if (line.len < 2) continue;
            if (std.mem.startsWith(u8, line, "N ")) {
                self.next_id = std.fmt.parseInt(u64, line[2..], 10) catch self.next_id;
                continue;
            }
            if (!std.mem.startsWith(u8, line, "T ")) continue;
            var parts = std.mem.splitScalar(u8, line[2..], ' ');
            const id = std.fmt.parseInt(u64, parts.next() orelse continue, 10) catch continue;
            const fire_at = std.fmt.parseInt(i64, parts.next() orelse continue, 10) catch continue;
            const generation = std.fmt.parseInt(u32, parts.next() orelse continue, 10) catch continue;
            const round_id = std.fmt.parseInt(u32, parts.next() orelse continue, 10) catch continue;
            const fired = std.mem.eql(u8, parts.next() orelse "0", "1");
            const host_key = parts.rest();
            try self.timers.append(self.allocator, .{
                .id = id,
                .host_key = try self.allocator.dupe(u8, host_key),
                .fire_at_ms = fire_at,
                .generation = generation,
                .round_id = round_id,
                .fired = fired,
            });
        }
    }

    pub fn acceptFire(self: *Scheduler, id: u64, generation: u32) bool {
        for (self.timers.items) |*timer| {
            if (timer.id != id) continue;
            if (timer.generation != generation) return false;
            if (timer.fired) return false;
            timer.fired = true;
            return true;
        }
        return false;
    }
};

test "stale timer generation is ignored" {
    var scheduler = Scheduler.init(std.testing.allocator);
    defer scheduler.deinit();
    const id = try scheduler.arm("group:g1", 10, 1);
    _ = try scheduler.arm("group:g1", 20, 1);
    try std.testing.expect(!scheduler.acceptFire(id, 1));
    try std.testing.expect(scheduler.due(20) != null);
    try std.testing.expect(scheduler.due(20) == null);
}

test "restored timer keeps generation and fired state" {
    var scheduler = Scheduler.init(std.testing.allocator);
    defer scheduler.deinit();
    const id = try scheduler.arm("group:g1", 10, 1);
    _ = try scheduler.arm("group:g1", 20, 1);
    const encoded = try scheduler.encode(std.testing.allocator);
    defer std.testing.allocator.free(encoded);
    var restored = Scheduler.init(std.testing.allocator);
    defer restored.deinit();
    try restored.load(encoded);
    try std.testing.expect(!restored.acceptFire(id, 1));
    try std.testing.expect(restored.due(20) != null);
}
