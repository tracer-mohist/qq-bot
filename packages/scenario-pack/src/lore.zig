//! Lexical lore search. Ranking uses token overlap only; no embeddings.

const std = @import("std");
const schema = @import("schema.zig");

pub const Hit = struct {
    id: []const u8,
    title: []const u8,
    score: u32,
    visibility: schema.Visibility,
};

pub const Options = struct {
    include_player: bool = false,
    include_gm: bool = false,
    limit: usize = 8,
};

/// Search `world.lore`. The caller owns the returned slice. Hit strings point
/// into `world` and stay valid for the lifetime of that world value.
pub fn search(
    allocator: std.mem.Allocator,
    pack_world: schema.World,
    query: []const u8,
    options: Options,
) std.mem.Allocator.Error![]Hit {
    const trimmed = std.mem.trim(u8, query, " \t\r\n");
    if (trimmed.len == 0 or options.limit == 0) return allocator.alloc(Hit, 0);

    var hits: std.ArrayList(Hit) = .empty;
    errdefer hits.deinit(allocator);

    for (pack_world.lore) |entry| {
        if (entry.visibility == .player and !options.include_player) continue;
        if (entry.visibility == .gm and !options.include_gm) continue;
        const score = scoreEntry(entry, trimmed);
        if (score == 0) continue;
        try hits.append(allocator, .{
            .id = entry.id,
            .title = entry.title,
            .score = score,
            .visibility = entry.visibility,
        });
    }

    std.mem.sort(Hit, hits.items, {}, compareHits);
    if (hits.items.len > options.limit) {
        hits.shrinkRetainingCapacity(options.limit);
    }
    return hits.toOwnedSlice(allocator);
}

fn compareHits(_: void, a: Hit, b: Hit) bool {
    if (a.score != b.score) return a.score > b.score;
    return std.mem.lessThan(u8, a.id, b.id);
}

fn scoreEntry(entry: schema.LoreEntry, query: []const u8) u32 {
    var score: u32 = 0;
    if (containsQuery(entry.title, query)) score += 10;
    if (containsQuery(entry.body, query)) score += 4;
    for (entry.tags) |tag| {
        if (containsQuery(tag, query)) score += 6;
    }
    score += tokenScore(entry, query);
    return score;
}

fn tokenScore(entry: schema.LoreEntry, query: []const u8) u32 {
    var score: u32 = 0;
    var index: usize = 0;
    var prev_cjk: ?struct { start: usize, end: usize } = null;

    while (index < query.len) {
        const start = index;
        const cp = nextCodepoint(query, &index) orelse break;
        if (isCjk(cp)) {
            score += fieldScore(entry, query[start..index], 3, 1, 2);
            if (prev_cjk) |prev| {
                score += fieldScore(entry, query[prev.start..index], 4, 2, 3);
            }
            prev_cjk = .{ .start = start, .end = index };
            continue;
        }
        prev_cjk = null;
        if (cp < 128 and std.ascii.isAlphanumeric(@intCast(cp))) {
            var end = index;
            while (end < query.len) {
                const peek_at = end;
                const peek = nextCodepoint(query, &end) orelse break;
                if (!(peek < 128 and std.ascii.isAlphanumeric(@intCast(peek)))) {
                    end = peek_at;
                    break;
                }
            }
            index = end;
            score += fieldScore(entry, query[start..end], 3, 1, 2);
        }
    }
    return score;
}

fn fieldScore(entry: schema.LoreEntry, token: []const u8, title_w: u32, body_w: u32, tag_w: u32) u32 {
    var score: u32 = 0;
    if (containsQuery(entry.title, token)) score += title_w;
    if (containsQuery(entry.body, token)) score += body_w;
    for (entry.tags) |tag| {
        if (containsQuery(tag, token)) score += tag_w;
    }
    return score;
}

fn containsQuery(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0 or needle.len > haystack.len) return false;
    if (isAscii(needle) and isAscii(haystack)) {
        return std.ascii.findIgnoreCase(haystack, needle) != null;
    }
    return std.mem.indexOf(u8, haystack, needle) != null;
}

fn isAscii(bytes: []const u8) bool {
    for (bytes) |c| {
        if (c >= 0x80) return false;
    }
    return true;
}

fn nextCodepoint(bytes: []const u8, index: *usize) ?u21 {
    if (index.* >= bytes.len) return null;
    const len = std.unicode.utf8ByteSequenceLength(bytes[index.*]) catch {
        index.* += 1;
        return null;
    };
    if (index.* + len > bytes.len) {
        index.* = bytes.len;
        return null;
    }
    const cp = std.unicode.utf8Decode(bytes[index.* .. index.* + len]) catch {
        index.* += 1;
        return null;
    };
    index.* += len;
    return cp;
}

fn isCjk(cp: u21) bool {
    return (cp >= 0x4E00 and cp <= 0x9FFF) or (cp >= 0x3400 and cp <= 0x4DBF);
}
