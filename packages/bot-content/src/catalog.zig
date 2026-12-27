//! Content-key catalog for prompts and QQ user copy.
//!
//! Projection contract for repository checks (file reads only; do not import
//! this module):
//! - `Key` is the authoritative set of content keys.
//! - Each key maps to exactly one `.txt` file under `prompts/` or `copy/`.
//! - `prompt_*` maps to `prompts/<kebab-case>.txt`.
//! - `copy_*` maps to `copy/<kebab-case>.txt`.
//! - `entries` lists every key, path, and placeholder name.
//! - Placeholders use `{{name}}` and must match both the file and `Args(key)`.
//! - Content files and `Key` must stay in one-to-one correspondence.
//! - `build.zig` registers each `.txt` file as an `@embedFile` import named by
//!   its catalog path, because module sources live in `src/`.

const std = @import("std");
const format = @import("format.zig");

/// Authoritative content keys. Repository projection checks treat this enum as
/// the source domain for files under `prompts/` and `copy/`.
pub const Key = enum {
    prompt_system,
    copy_help,
    copy_unknown_command,
    copy_empty_message,
    copy_model_unavailable,
    copy_model_timeout,
    copy_model_rate_limited,
    copy_internal_error,
    copy_unsupported_message,
};

pub const Entry = struct {
    key: Key,
    path: []const u8,
    placeholders: []const []const u8,
};

/// Parseable key-to-file table. Keep field syntax stable for projection checks.
pub const entries = [_]Entry{
    .{ .key = .prompt_system, .path = "prompts/system.txt", .placeholders = &.{"bot_name"} },
    .{ .key = .copy_help, .path = "copy/help.txt", .placeholders = &.{} },
    .{ .key = .copy_unknown_command, .path = "copy/unknown-command.txt", .placeholders = &.{"command"} },
    .{ .key = .copy_empty_message, .path = "copy/empty-message.txt", .placeholders = &.{} },
    .{ .key = .copy_model_unavailable, .path = "copy/model-unavailable.txt", .placeholders = &.{} },
    .{ .key = .copy_model_timeout, .path = "copy/model-timeout.txt", .placeholders = &.{} },
    .{ .key = .copy_model_rate_limited, .path = "copy/model-rate-limited.txt", .placeholders = &.{} },
    .{ .key = .copy_internal_error, .path = "copy/internal-error.txt", .placeholders = &.{} },
    .{ .key = .copy_unsupported_message, .path = "copy/unsupported-message.txt", .placeholders = &.{} },
};

pub fn Args(comptime key: Key) type {
    return switch (key) {
        .prompt_system => struct { bot_name: []const u8 },
        .copy_unknown_command => struct { command: []const u8 },
        .copy_help,
        .copy_empty_message,
        .copy_model_unavailable,
        .copy_model_timeout,
        .copy_model_rate_limited,
        .copy_internal_error,
        .copy_unsupported_message,
        => struct {},
    };
}

pub fn entry(key: Key) Entry {
    return switch (key) {
        inline else => |k| comptime findEntry(k),
    };
}

pub fn path(key: Key) []const u8 {
    return entry(key).path;
}

pub fn placeholders(key: Key) []const []const u8 {
    return entry(key).placeholders;
}

pub fn text(key: Key) []const u8 {
    return switch (key) {
        inline else => |k| comptime load(k),
    };
}

pub fn formatText(
    allocator: std.mem.Allocator,
    comptime key: Key,
    args: Args(key),
) (std.mem.Allocator.Error || format.Error)![]u8 {
    return format.render(allocator, comptime load(key), args);
}

fn findEntry(comptime key: Key) Entry {
    inline for (entries) |item| {
        if (item.key == key) return item;
    }
    @compileError("missing catalog entry for " ++ @tagName(key));
}

fn load(comptime key: Key) []const u8 {
    const item = findEntry(key);
    // Import names are registered in build.zig and match catalog paths.
    return stripFinalNewline(@embedFile(item.path));
}

fn stripFinalNewline(bytes: []const u8) []const u8 {
    if (std.mem.cutSuffix(u8, bytes, "\n")) |without_lf| {
        if (std.mem.cutSuffix(u8, without_lf, "\r")) |without_crlf| return without_crlf;
        return without_lf;
    }
    return bytes;
}

fn expectedPath(comptime key: Key) []const u8 {
    const name = @tagName(key);
    if (std.mem.cutPrefix(u8, name, "prompt_")) |rest| {
        return "prompts/" ++ kebab(rest) ++ ".txt";
    }
    if (std.mem.cutPrefix(u8, name, "copy_")) |rest| {
        return "copy/" ++ kebab(rest) ++ ".txt";
    }
    @compileError("content key must start with prompt_ or copy_: " ++ name);
}

fn kebab(comptime snake: []const u8) []const u8 {
    comptime {
        var out: []const u8 = &.{};
        for (snake) |c| {
            out = out ++ .{if (c == '_') '-' else c};
        }
        return out;
    }
}

fn verifyCatalog() void {
    comptime {
        @setEvalBranchQuota(100_000);
        const key_names = std.meta.fieldNames(Key);
        if (entries.len != key_names.len) {
            @compileError("catalog entries must match Key variants one-to-one");
        }

        var seen_keys: [key_names.len]bool = @splat(false);
        var seen_paths: [entries.len]bool = @splat(false);

        for (entries, 0..) |item, i| {
            const key_index = @backingInt(item.key);
            if (seen_keys[key_index]) {
                @compileError("duplicate catalog key " ++ @tagName(item.key));
            }
            seen_keys[key_index] = true;

            const expected = expectedPath(item.key);
            if (!std.mem.eql(u8, item.path, expected)) {
                @compileError("catalog path for " ++ @tagName(item.key) ++ " must be " ++ expected);
            }

            for (entries[0..i]) |prior| {
                if (std.mem.eql(u8, prior.path, item.path)) {
                    @compileError("duplicate catalog path " ++ item.path);
                }
            }
            seen_paths[i] = true;

            const loaded = load(item.key);
            if (loaded.len == 0) {
                @compileError("content file is empty: " ++ item.path);
            }

            const found = format.collectPlaceholders(loaded);
            if (!format.sameNameSet(found, item.placeholders)) {
                @compileError("placeholder mismatch in " ++ item.path);
            }

            const arg_names = std.meta.fieldNames(Args(item.key));
            if (arg_names.len != item.placeholders.len) {
                @compileError("Args fields must match placeholders for " ++ @tagName(item.key));
            }
            for (item.placeholders) |placeholder| {
                if (!format.isPlaceholderName(placeholder)) {
                    @compileError("invalid placeholder name " ++ placeholder);
                }
                var matched = false;
                for (arg_names) |arg_name| {
                    if (std.mem.eql(u8, arg_name, placeholder)) matched = true;
                }
                if (!matched) {
                    @compileError("Args missing field " ++ placeholder ++ " for " ++ @tagName(item.key));
                }
            }
        }

        for (seen_keys) |was_seen| {
            if (!was_seen) @compileError("Key variant missing from catalog entries");
        }
        for (seen_paths) |was_seen| {
            if (!was_seen) @compileError("catalog path slot unused");
        }
    }
}

comptime {
    verifyCatalog();
}

test "every key loads non-empty text from its catalog path" {
    inline for (entries) |item| {
        const loaded = comptime load(item.key);
        try std.testing.expect(loaded.len > 0);
        try std.testing.expectEqualStrings(path(item.key), item.path);
        try std.testing.expect(format.sameNameSet(item.placeholders, comptime format.collectPlaceholders(loaded)));
    }
}

test "kebab-case path mapping stays aligned with keys" {
    try std.testing.expectEqualStrings("prompts/system.txt", path(.prompt_system));
    try std.testing.expectEqualStrings("copy/unknown-command.txt", path(.copy_unknown_command));
    try std.testing.expectEqualStrings("copy/model-rate-limited.txt", path(.copy_model_rate_limited));
}

test "prompts and copy directories project onto catalog paths" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;

    var root = try openPackageRoot(io);
    defer root.close(io);

    try expectDirectoryMatches(allocator, io, root, "prompts", "prompt_");
    try expectDirectoryMatches(allocator, io, root, "copy", "copy_");
}

fn openPackageRoot(io: std.Io) !std.Io.Dir {
    const src_dir = std.fs.path.dirname(@src().file) orelse ".";
    if (std.fs.path.dirname(src_dir)) |package_root| {
        if (try openIfPresent(io, package_root)) |dir| return dir;
    }
    if (try openIfPresent(io, "packages/bot-content")) |dir| return dir;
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

fn expectDirectoryMatches(
    allocator: std.mem.Allocator,
    io: std.Io,
    root: std.Io.Dir,
    dirname: []const u8,
    key_prefix: []const u8,
) !void {
    var dir = try root.openDir(io, dirname, .{ .iterate = true });
    defer dir.close(io);

    var found: std.ArrayList([]const u8) = .empty;
    defer {
        for (found.items) |name| allocator.free(name);
        found.deinit(allocator);
    }

    var iterator = dir.iterate();
    while (try iterator.next(io)) |item| {
        if (item.kind != .file) return error.UnexpectedContentDirectoryEntry;
        if (!std.mem.endsWith(u8, item.name, ".txt")) return error.UnexpectedContentFile;
        try found.append(allocator, try allocator.dupe(u8, item.name));
    }

    var expected_count: usize = 0;
    inline for (entries) |item| {
        if (std.mem.startsWith(u8, @tagName(item.key), key_prefix)) {
            expected_count += 1;
            const basename = std.fs.path.basename(item.path);
            try std.testing.expect(format.containsName(found.items, basename));
            try expectFileMatchesEmbed(allocator, io, dir, basename, text(item.key));
        }
    }
    try std.testing.expectEqual(expected_count, found.items.len);
}

fn expectFileMatchesEmbed(
    allocator: std.mem.Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    basename: []const u8,
    embedded: []const u8,
) !void {
    var file = try dir.openFile(io, basename, .{});
    defer file.close(io);

    var reader_buffer: [4096]u8 = undefined;
    var file_reader = file.reader(io, &reader_buffer);
    const bytes = try file_reader.interface.allocRemaining(allocator, .unlimited);
    defer allocator.free(bytes);

    try std.testing.expectEqualStrings(embedded, stripFinalNewline(bytes));
}
