//! Placeholder scanning and substitution for content templates.
//!
//! Templates use `{{name}}` placeholders. Single `{` and `}` characters are
//! literal, so JSON examples can appear in prompt text. Placeholder names are
//! snake_case identifiers.

const std = @import("std");

pub const Error = error{
    InvalidPlaceholder,
    UnknownPlaceholder,
    UnusedPlaceholder,
};

pub fn isPlaceholderName(name: []const u8) bool {
    if (name.len == 0) return false;
    if (!std.ascii.isLower(name[0])) return false;
    for (name[1..]) |c| {
        if (!(std.ascii.isLower(c) or std.ascii.isDigit(c) or c == '_')) return false;
    }
    return true;
}

/// Returns the next `{{name}}` in `template` at or after `start`, or null.
pub fn nextPlaceholder(template: []const u8, start: usize) Error!?Placeholder {
    var i = start;
    while (i < template.len) {
        if (i + 1 < template.len and template[i] == '{' and template[i + 1] == '{') {
            const name_start = i + 2;
            const rel_end = std.mem.find(u8, template[name_start..], "}}") orelse return error.InvalidPlaceholder;
            const name = template[name_start .. name_start + rel_end];
            if (!isPlaceholderName(name)) return error.InvalidPlaceholder;
            return .{
                .start = i,
                .end = name_start + rel_end + 2,
                .name = name,
            };
        }
        if (i + 1 < template.len and template[i] == '}' and template[i + 1] == '}') {
            return error.InvalidPlaceholder;
        }
        i += 1;
    }
    return null;
}

pub const Placeholder = struct {
    start: usize,
    end: usize,
    name: []const u8,
};

pub fn collectPlaceholders(comptime template: []const u8) []const []const u8 {
    comptime {
        var names: []const []const u8 = &.{};
        var cursor: usize = 0;
        while (true) {
            const found = nextPlaceholder(template, cursor) catch |err| {
                @compileError("invalid placeholder in content template: " ++ @errorName(err));
            };
            const placeholder = found orelse break;
            if (!containsName(names, placeholder.name)) {
                names = names ++ .{placeholder.name};
            }
            cursor = placeholder.end;
        }
        return names;
    }
}

pub fn containsName(names: []const []const u8, name: []const u8) bool {
    for (names) |candidate| {
        if (std.mem.eql(u8, candidate, name)) return true;
    }
    return false;
}

pub fn sameNameSet(a: []const []const u8, b: []const []const u8) bool {
    if (a.len != b.len) return false;
    for (a) |name| {
        if (!containsName(b, name)) return false;
    }
    return true;
}

/// Substitute `{{name}}` using fields of `args`. Every placeholder must have a
/// matching field, and every field must appear in the template.
pub fn render(allocator: std.mem.Allocator, template: []const u8, args: anytype) (std.mem.Allocator.Error || Error)![]u8 {
    const Args = @TypeOf(args);
    const arg_names = comptime std.meta.fieldNames(Args);

    var seen: [arg_names.len]bool = @splat(false);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    var cursor: usize = 0;
    while (try nextPlaceholder(template, cursor)) |placeholder| {
        try out.appendSlice(allocator, template[cursor..placeholder.start]);
        const value = argValue(args, placeholder.name) orelse return error.UnknownPlaceholder;
        try out.appendSlice(allocator, value);
        markSeen(arg_names, &seen, placeholder.name);
        cursor = placeholder.end;
    }
    try out.appendSlice(allocator, template[cursor..]);

    for (seen) |was_seen| {
        if (!was_seen) return error.UnusedPlaceholder;
    }
    return try out.toOwnedSlice(allocator);
}

fn argValue(args: anytype, name: []const u8) ?[]const u8 {
    const Args = @TypeOf(args);
    const arg_names = comptime std.meta.fieldNames(Args);
    inline for (arg_names) |field_name| {
        if (std.mem.eql(u8, field_name, name)) {
            return @field(args, field_name);
        }
    }
    return null;
}

fn markSeen(comptime arg_names: []const [:0]const u8, seen: *[arg_names.len]bool, name: []const u8) void {
    inline for (arg_names, 0..) |field_name, i| {
        if (std.mem.eql(u8, field_name, name)) {
            seen[i] = true;
            return;
        }
    }
}

test "placeholder names are snake_case identifiers" {
    try std.testing.expect(isPlaceholderName("bot_name"));
    try std.testing.expect(isPlaceholderName("command"));
    try std.testing.expect(!isPlaceholderName(""));
    try std.testing.expect(!isPlaceholderName("Bot"));
    try std.testing.expect(!isPlaceholderName("1command"));
    try std.testing.expect(!isPlaceholderName("bot-name"));
}

test "scanner accepts literal braces and rejects malformed placeholders" {
    const found = (try nextPlaceholder("use {json} and {{command}}", 0)).?;
    try std.testing.expectEqualStrings("command", found.name);
    try std.testing.expectError(error.InvalidPlaceholder, nextPlaceholder("{{", 0));
    try std.testing.expectError(error.InvalidPlaceholder, nextPlaceholder("{{Bad}}", 0));
    try std.testing.expectError(error.InvalidPlaceholder, nextPlaceholder("end }}", 0));
}

test "render substitutes declared fields" {
    const allocator = std.testing.allocator;
    const rendered = try render(allocator, "hello {{name}}", .{ .name = "qq" });
    defer allocator.free(rendered);
    try std.testing.expectEqualStrings("hello qq", rendered);
}

test "render rejects unknown or unused placeholders" {
    const allocator = std.testing.allocator;
    try std.testing.expectError(error.UnknownPlaceholder, render(allocator, "hello {{name}}", .{}));
    try std.testing.expectError(error.UnusedPlaceholder, render(allocator, "hello", .{ .name = "qq" }));
}

test "render inserts hostile placeholder values without rescanning" {
    const allocator = std.testing.allocator;

    const braced = try render(allocator, "name={{name}}", .{ .name = "{{inject}}" });
    defer allocator.free(braced);
    try std.testing.expectEqualStrings("name={{inject}}", braced);

    const multiline = try render(allocator, "cmd={{name}}", .{ .name = "line1\nline2" });
    defer allocator.free(multiline);
    try std.testing.expectEqualStrings("cmd=line1\nline2", multiline);

    const empty = try render(allocator, "cmd={{name}}!", .{ .name = "" });
    defer allocator.free(empty);
    try std.testing.expectEqualStrings("cmd=!", empty);
}

test "render frees partial output when a later placeholder fails" {
    const allocator = std.testing.allocator;
    try std.testing.expectError(
        error.UnknownPlaceholder,
        render(allocator, "a {{name}} b {{missing}}", .{ .name = "x" }),
    );
}

test "render reports OutOfMemory without leaking" {
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    try std.testing.expectError(
        error.OutOfMemory,
        render(failing.allocator(), "hello {{name}}", .{ .name = "qq" }),
    );
}
