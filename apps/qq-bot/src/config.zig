//! Runtime configuration and environment secrets.
//!
//! Non-secret defaults live in `config/runtime.zon`. Secrets are read only
//! from `QQ_BOT_APP_ID`, `QQ_BOT_APP_SECRET`, and `DEEPSEEK_API_KEY`.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

pub const Transport = enum {
    websocket,
    webhook,
};

pub const Runtime = struct {
    transport: Transport = .websocket,
    bot_name: []const u8 = "qq-bot",
    qq_api_base: []const u8 = "https://api.bot.qq.com",
    deepseek_base_url: []const u8 = "https://api.deepseek.com",
    deepseek_model: []const u8 = "deepseek-flash",
    webhook_bind: []const u8 = "127.0.0.1",
    webhook_port: u16 = 8080,
    intents: u32 = 1 << 25,
    shard_id: u32 = 0,
    shard_count: u32 = 1,
    max_session_turns: u32 = 12,
    reconnect_backoff_ms: u32 = 1000,
    log_message_bodies: bool = false,
    data_dir: []const u8 = "var/qq-bot",
    action_timeout_ms: u32 = 60_000,
    action_char_limit: u32 = 80,
    outbox_max_chars: u32 = 1500,
    outbox_min_interval_ms: u32 = 400,
    log_segment_records: u32 = 256,
    prng_seed: u64 = 1,
    persist_delete: bool = false,
    evict_paused_games: bool = false,
};

pub const Secrets = struct {
    app_id: []const u8,
    app_secret: []const u8,
    deepseek_api_key: []const u8,
};

pub const LoadError = error{
    MissingAppId,
    MissingAppSecret,
    MissingDeepSeekApiKey,
    EmptySecret,
    ConfigNotFound,
    ConfigParseFailed,
} || Allocator.Error || Io.Dir.ReadFileAllocError;

pub const Loaded = struct {
    runtime: Runtime,
    secrets: Secrets,
    arena: std.heap.ArenaAllocator,

    pub fn deinit(self: *Loaded) void {
        self.arena.deinit();
        self.* = undefined;
    }
};

pub fn load(io: Io, gpa: Allocator, environ: *const std.process.Environ.Map) LoadError!Loaded {
    var arena = std.heap.ArenaAllocator.init(gpa);
    errdefer arena.deinit();
    const allocator = arena.allocator();

    const runtime = try loadRuntime(io, gpa, allocator);
    const secrets = try loadSecrets(allocator, environ);
    return .{
        .runtime = runtime,
        .secrets = secrets,
        .arena = arena,
    };
}

pub fn loadRuntime(io: Io, gpa: Allocator, arena: Allocator) LoadError!Runtime {
    const path = try findRuntimePath(io, gpa);
    defer gpa.free(path);
    const source = Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(64 * 1024)) catch |err| switch (err) {
        error.FileNotFound => return error.ConfigNotFound,
        else => |e| return e,
    };
    defer gpa.free(source);
    const source_z = try gpa.dupeSentinel(u8, source, 0);
    defer gpa.free(source_z);

    var diagnostics: std.zon.parse.Diagnostics = undefined;
    return std.zon.parse.fromSlice(Runtime, .{
        .gpa = gpa,
        .arena = arena,
        .source = source_z,
        .diagnostics = &diagnostics,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.ParseZon => return error.ConfigParseFailed,
    };
}

pub fn loadSecrets(allocator: Allocator, environ: *const std.process.Environ.Map) LoadError!Secrets {
    return .{
        .app_id = try requireSecret(allocator, environ, "QQ_BOT_APP_ID", error.MissingAppId),
        .app_secret = try requireSecret(allocator, environ, "QQ_BOT_APP_SECRET", error.MissingAppSecret),
        .deepseek_api_key = try requireSecret(allocator, environ, "DEEPSEEK_API_KEY", error.MissingDeepSeekApiKey),
    };
}

fn requireSecret(
    allocator: Allocator,
    environ: *const std.process.Environ.Map,
    name: []const u8,
    missing: LoadError,
) LoadError![]const u8 {
    const value = environ.get(name) orelse return missing;
    if (value.len == 0) return error.EmptySecret;
    return allocator.dupe(u8, value);
}

fn findRuntimePath(io: Io, gpa: Allocator) LoadError![]u8 {
    const candidates = [_][]const u8{
        "config/runtime.zon",
        "../../config/runtime.zon",
        "../config/runtime.zon",
    };
    for (candidates) |candidate| {
        Io.Dir.cwd().access(io, candidate, .{}) catch continue;
        return gpa.dupe(u8, candidate);
    }
    return error.ConfigNotFound;
}

test "runtime defaults cover C2C and group intents" {
    const runtime = Runtime{};
    try std.testing.expectEqual(Transport.websocket, runtime.transport);
    try std.testing.expectEqual(@as(u32, 1 << 25), runtime.intents);
    try std.testing.expect(!runtime.log_message_bodies);
}

test "runtime.zon parses into the config struct" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const runtime = try loadRuntime(io, gpa, arena.allocator());
    try std.testing.expectEqual(Transport.websocket, runtime.transport);
    try std.testing.expectEqualStrings("https://api.bot.qq.com", runtime.qq_api_base);
    try std.testing.expectEqualStrings("deepseek-flash", runtime.deepseek_model);
    try std.testing.expectEqual(@as(u16, 8080), runtime.webhook_port);
}

test "missing secrets fail without echoing values" {
    var map = std.process.Environ.Map.init(std.testing.allocator);
    defer map.deinit();
    try std.testing.expectError(error.MissingAppId, loadSecrets(std.testing.allocator, &map));
}
