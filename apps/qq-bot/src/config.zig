//! Runtime configuration and environment secrets.
//!
//! Non-secret defaults live in the file named by `QQ_BOT_RUNTIME_CONFIG`.
//! Secrets are read only from `QQ_BOT_APP_ID`, `QQ_BOT_APP_SECRET`, and
//! `DEEPSEEK_API_KEY`.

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
    gateway_fetch_min_interval_ms: u32 = 30_000,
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

pub const runtime_config_env = "QQ_BOT_RUNTIME_CONFIG";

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

    const runtime = try loadRuntime(io, gpa, allocator, environ);
    const secrets = try loadSecrets(allocator, environ);
    return .{
        .runtime = runtime,
        .secrets = secrets,
        .arena = arena,
    };
}

pub fn loadRuntime(
    io: Io,
    gpa: Allocator,
    arena: Allocator,
    environ: *const std.process.Environ.Map,
) LoadError!Runtime {
    const path = environ.get(runtime_config_env) orelse return error.ConfigNotFound;
    if (path.len == 0) return error.ConfigNotFound;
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

test "runtime defaults cover C2C and group intents" {
    const runtime = Runtime{};
    try std.testing.expectEqual(Transport.websocket, runtime.transport);
    try std.testing.expectEqual(@as(u32, 1 << 25), runtime.intents);
    try std.testing.expect(!runtime.log_message_bodies);
    try std.testing.expectEqual(@as(u32, 30_000), runtime.gateway_fetch_min_interval_ms);
}

test "runtime config loads from QQ_BOT_RUNTIME_CONFIG outside the checkout" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{
        .sub_path = "runtime.zon",
        .data =
        \\.{
        \\    .transport = .websocket,
        \\    .qq_api_base = "https://api.bot.qq.com",
        \\    .deepseek_model = "deepseek-flash",
        \\    .webhook_port = 8080,
        \\}
        ,
    });
    const path = try std.fmt.allocPrint(gpa, ".zig-cache/tmp/{s}/runtime.zon", .{tmp.sub_path[0..]});
    defer gpa.free(path);

    var map = std.process.Environ.Map.init(gpa);
    defer map.deinit();
    try map.put(runtime_config_env, path);

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const runtime = try loadRuntime(io, gpa, arena.allocator(), &map);
    try std.testing.expectEqual(Transport.websocket, runtime.transport);
    try std.testing.expectEqualStrings("https://api.bot.qq.com", runtime.qq_api_base);
    try std.testing.expectEqualStrings("deepseek-flash", runtime.deepseek_model);
    try std.testing.expectEqual(@as(u16, 8080), runtime.webhook_port);
}

test "checked-in runtime.zon parses through QQ_BOT_RUNTIME_CONFIG" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var map = std.process.Environ.Map.init(gpa);
    defer map.deinit();
    try map.put(runtime_config_env, "config/runtime.zon");
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const runtime = try loadRuntime(io, gpa, arena.allocator(), &map);
    try std.testing.expectEqual(Transport.websocket, runtime.transport);
    try std.testing.expectEqualStrings("https://api.bot.qq.com", runtime.qq_api_base);
    try std.testing.expectEqualStrings("deepseek-flash", runtime.deepseek_model);
    try std.testing.expectEqual(@as(u16, 8080), runtime.webhook_port);
}

test "missing runtime config path fails closed" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var map = std.process.Environ.Map.init(gpa);
    defer map.deinit();
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    try std.testing.expectError(error.ConfigNotFound, loadRuntime(io, gpa, arena.allocator(), &map));

    try map.put(runtime_config_env, "");
    try std.testing.expectError(error.ConfigNotFound, loadRuntime(io, gpa, arena.allocator(), &map));

    try map.put(runtime_config_env, ".zig-cache/tmp/missing-runtime.zon");
    try std.testing.expectError(error.ConfigNotFound, loadRuntime(io, gpa, arena.allocator(), &map));
}

test "missing secrets fail without echoing values" {
    var map = std.process.Environ.Map.init(std.testing.allocator);
    defer map.deinit();
    try std.testing.expectError(error.MissingAppId, loadSecrets(std.testing.allocator, &map));
}
