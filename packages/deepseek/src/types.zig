//! Chat Completions request and response types for the DeepSeek API.

const std = @import("std");

pub const default_base_url = "https://api.deepseek.com";
pub const default_model = "deepseek-flash";
pub const chat_completions_path = "/chat/completions";
pub const api_key_env_name = "DEEPSEEK_API_KEY";

pub const Role = enum {
    system,
    user,
    assistant,
    tool,
};

pub const Message = struct {
    role: Role,
    content: ?[]const u8 = null,
    name: ?[]const u8 = null,
    tool_call_id: ?[]const u8 = null,
    tool_calls: ?[]const ToolCall = null,
};

pub const ResponseFormat = struct {
    type: Type,

    pub const Type = enum {
        text,
        json_object,
    };
};

pub const FunctionDefinition = struct {
    name: []const u8,
    description: ?[]const u8 = null,
    parameters: ?std.json.Value = null,
    strict: ?bool = null,
};

pub const Tool = struct {
    type: []const u8 = "function",
    function: FunctionDefinition,
};

pub const ToolChoice = union(enum) {
    none,
    auto,
    required,
    function: []const u8,

    pub fn jsonStringify(choice: ToolChoice, jw: anytype) !void {
        switch (choice) {
            .none => try jw.write("none"),
            .auto => try jw.write("auto"),
            .required => try jw.write("required"),
            .function => |name| {
                try jw.beginObject();
                try jw.objectField("type");
                try jw.write("function");
                try jw.objectField("function");
                try jw.beginObject();
                try jw.objectField("name");
                try jw.write(name);
                try jw.endObject();
                try jw.endObject();
            },
        }
    }
};

pub const Thinking = struct {
    type: Type,

    pub const Type = enum {
        enabled,
        disabled,
    };
};

pub const ReasoningEffort = enum {
    none,
    low,
    high,
    max,
};

pub const StreamOptions = struct {
    include_usage: bool = false,
};

pub const ChatRequest = struct {
    model: []const u8 = default_model,
    messages: []const Message,
    stream: ?bool = null,
    stream_options: ?StreamOptions = null,
    thinking: ?Thinking = null,
    reasoning_effort: ?ReasoningEffort = null,
    max_tokens: ?u32 = null,
    temperature: ?f32 = null,
    top_p: ?f32 = null,
    user_id: ?[]const u8 = null,
    tools: ?[]const Tool = null,
    tool_choice: ?ToolChoice = null,
    response_format: ?ResponseFormat = null,
};

pub const Usage = struct {
    prompt_tokens: u32 = 0,
    completion_tokens: u32 = 0,
    total_tokens: u32 = 0,
    prompt_cache_hit_tokens: u32 = 0,
    prompt_cache_miss_tokens: u32 = 0,
};

pub const ToolCallFunction = struct {
    name: []const u8 = "",
    arguments: []const u8 = "",
};

pub const ToolCall = struct {
    index: u32 = 0,
    id: []const u8 = "",
    type: []const u8 = "function",
    function: ToolCallFunction = .{},
};

/// Rebuilds complete tool calls from streaming deltas. DeepSeek sends the
/// call id and function name first, then appends argument fragments.
pub const ToolCallAssembler = struct {
    allocator: std.mem.Allocator,
    calls: std.ArrayList(OwnedToolCall) = .empty,

    pub const OwnedToolCall = struct {
        index: u32,
        id: std.ArrayList(u8) = .empty,
        name: std.ArrayList(u8) = .empty,
        arguments: std.ArrayList(u8) = .empty,

        fn deinit(self: *OwnedToolCall, allocator: std.mem.Allocator) void {
            self.id.deinit(allocator);
            self.name.deinit(allocator);
            self.arguments.deinit(allocator);
            self.* = undefined;
        }
    };

    pub fn init(allocator: std.mem.Allocator) ToolCallAssembler {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *ToolCallAssembler) void {
        for (self.calls.items) |*call| call.deinit(self.allocator);
        self.calls.deinit(self.allocator);
        self.* = undefined;
    }

    pub fn apply(self: *ToolCallAssembler, delta: ToolCall) !void {
        const slot = try self.slotFor(delta.index);
        if (delta.id.len > 0) {
            slot.id.clearRetainingCapacity();
            try slot.id.appendSlice(self.allocator, delta.id);
        }
        if (delta.function.name.len > 0) {
            slot.name.clearRetainingCapacity();
            try slot.name.appendSlice(self.allocator, delta.function.name);
        }
        if (delta.function.arguments.len > 0) {
            try slot.arguments.appendSlice(self.allocator, delta.function.arguments);
        }
    }

    fn slotFor(self: *ToolCallAssembler, index: u32) !*OwnedToolCall {
        for (self.calls.items) |*call| {
            if (call.index == index) return call;
        }
        try self.calls.append(self.allocator, .{ .index = index });
        return &self.calls.items[self.calls.items.len - 1];
    }
};

pub const ChatMessage = struct {
    role: []const u8 = "assistant",
    content: ?[]const u8 = null,
    reasoning_content: ?[]const u8 = null,
    tool_calls: []const ToolCall = &.{},
};

pub const Choice = struct {
    index: u32 = 0,
    finish_reason: ?[]const u8 = null,
    message: ChatMessage = .{},
};

pub const ChatCompletion = struct {
    id: []const u8 = "",
    object: []const u8 = "chat.completion",
    created: i64 = 0,
    model: []const u8 = "",
    choices: []const Choice = &.{},
    usage: ?Usage = null,
};

pub const Delta = struct {
    role: ?[]const u8 = null,
    content: ?[]const u8 = null,
    reasoning_content: ?[]const u8 = null,
    tool_calls: []const ToolCall = &.{},
};

pub const ChunkChoice = struct {
    index: u32 = 0,
    finish_reason: ?[]const u8 = null,
    delta: Delta = .{},
};

pub const ChatCompletionChunk = struct {
    id: []const u8 = "",
    object: []const u8 = "chat.completion.chunk",
    created: i64 = 0,
    model: []const u8 = "",
    choices: []const ChunkChoice = &.{},
    usage: ?Usage = null,
};

pub const ApiErrorBody = struct {
    message: []const u8 = "",
    type: []const u8 = "",
    code: ?[]const u8 = null,
};

pub const ApiErrorEnvelope = struct {
    @"error": ApiErrorBody = .{},
};

pub const FailureKind = enum {
    rate_limited,
    server_error,
    unauthorized,
    insufficient_balance,
    invalid_request,
    http_error,
};

pub fn classifyStatus(status: std.http.Status) ?FailureKind {
    const code = @backingInt(status);
    return switch (code) {
        429 => .rate_limited,
        401 => .unauthorized,
        402 => .insufficient_balance,
        400, 422 => .invalid_request,
        else => if (status.class() == .server_error)
            .server_error
        else if (status.class() == .success)
            null
        else
            .http_error,
    };
}

pub fn isRetryable(kind: FailureKind) bool {
    return kind == .rate_limited or kind == .server_error;
}

/// Parse a JSON object from assistant `content` when `response_format` is
/// `json_object`. The returned parse owns its allocations.
pub fn parseJsonContent(
    comptime T: type,
    allocator: std.mem.Allocator,
    content: []const u8,
) std.json.ParseError(std.json.Scanner)!std.json.Parsed(T) {
    return std.json.parseFromSlice(T, allocator, content, .{
        .ignore_unknown_fields = true,
        .allocate = .alloc_always,
    });
}

test "classifies HTTP 429 and 5xx as retryable" {
    try std.testing.expectEqual(FailureKind.rate_limited, classifyStatus(.too_many_requests).?);
    try std.testing.expectEqual(FailureKind.server_error, classifyStatus(.internal_server_error).?);
    try std.testing.expectEqual(FailureKind.server_error, classifyStatus(.bad_gateway).?);
    try std.testing.expectEqual(FailureKind.server_error, classifyStatus(.service_unavailable).?);
    try std.testing.expectEqual(FailureKind.server_error, classifyStatus(.gateway_timeout).?);
    try std.testing.expect(isRetryable(.rate_limited));
    try std.testing.expect(isRetryable(.server_error));
    try std.testing.expect(!isRetryable(.unauthorized));
    try std.testing.expect(!isRetryable(.invalid_request));
    try std.testing.expect(classifyStatus(.ok) == null);
}

test "serializes a chat request without null optional fields" {
    const request: ChatRequest = .{
        .messages = &.{.{ .role = .user, .content = "Hello" }},
        .stream = false,
        .thinking = .{ .type = .disabled },
    };
    const json = try std.json.Stringify.valueAlloc(std.testing.allocator, request, .{
        .emit_null_optional_fields = false,
    });
    defer std.testing.allocator.free(json);

    try std.testing.expect(std.mem.indexOf(u8, json, "\"model\":\"deepseek-flash\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"role\":\"user\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"thinking\":{\"type\":\"disabled\"}") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "max_tokens") == null);
    try std.testing.expect(std.mem.indexOf(u8, json, "DEEPSEEK_API_KEY") == null);
}

test "parses a chat completion while ignoring unknown fields" {
    const body =
        \\{
        \\  "id": "cmpl-1",
        \\  "object": "chat.completion",
        \\  "created": 1,
        \\  "model": "deepseek-flash",
        \\  "choices": [{
        \\    "index": 0,
        \\    "finish_reason": "stop",
        \\    "message":{"role":"assistant","content":"Hi","reasoning_content":null}
        \\  }],
        \\  "usage": {"prompt_tokens": 3, "completion_tokens": 1, "total_tokens": 4},
        \\  "system_fingerprint": "fp"
        \\}
    ;
    var parsed = try std.json.parseFromSlice(ChatCompletion, std.testing.allocator, body, .{
        .ignore_unknown_fields = true,
    });
    defer parsed.deinit();

    try std.testing.expectEqualStrings("cmpl-1", parsed.value.id);
    try std.testing.expectEqualStrings("Hi", parsed.value.choices[0].message.content.?);
    try std.testing.expectEqual(@as(u32, 4), parsed.value.usage.?.total_tokens);
}

test "parses a streaming chunk and a DeepSeek error envelope" {
    const chunk_json =
        \\{"id":"cmpl-1","choices":[{"index":0,
        \\ "delta":{"content":" world"},"finish_reason":null}]}
    ;
    var chunk = try std.json.parseFromSlice(ChatCompletionChunk, std.testing.allocator, chunk_json, .{
        .ignore_unknown_fields = true,
    });
    defer chunk.deinit();
    try std.testing.expectEqualStrings(" world", chunk.value.choices[0].delta.content.?);

    const err_json =
        \\{"error":{"message":"Rate limit reached",
        \\ "type":"rate_limit_error","code":"rate_limit"}}
    ;
    var envelope = try std.json.parseFromSlice(ApiErrorEnvelope, std.testing.allocator, err_json, .{
        .ignore_unknown_fields = true,
    });
    defer envelope.deinit();
    try std.testing.expectEqualStrings("Rate limit reached", envelope.value.@"error".message);
}

test "serializes tools, tool_choice, and json_object response_format" {
    var schema = try std.json.parseFromSlice(std.json.Value, std.testing.allocator,
        \\{"type":"object","properties":{"q":{"type":"string"}}}
    , .{});
    defer schema.deinit();

    const request: ChatRequest = .{
        .messages = &.{
            .{ .role = .user, .content = "weather" },
            .{ .role = .assistant, .content = null, .tool_calls = &.{.{
                .id = "call_1",
                .function = .{ .name = "lookup", .arguments = "{\"q\":\"x\"}" },
            }} },
            .{ .role = .tool, .content = "ok", .tool_call_id = "call_1" },
        },
        .tools = &.{.{
            .function = .{
                .name = "lookup",
                .description = "lookup",
                .parameters = schema.value,
            },
        }},
        .tool_choice = .{ .function = "lookup" },
        .response_format = .{ .type = .json_object },
        .thinking = .{ .type = .disabled },
    };
    const json = try std.json.Stringify.valueAlloc(std.testing.allocator, request, .{
        .emit_null_optional_fields = false,
    });
    defer std.testing.allocator.free(json);

    try std.testing.expect(std.mem.indexOf(u8, json, "\"tools\":[") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"name\":\"lookup\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"tool_choice\":{\"type\":\"function\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"response_format\":{\"type\":\"json_object\"}") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"tool_call_id\":\"call_1\"") != null);
}

test "parses tool_calls and json_object assistant content" {
    const body =
        \\{"id":"cmpl-tools","choices":[{"index":0,"finish_reason":"tool_calls",
        \\ "message":{"role":"assistant","content":null,"tool_calls":[
        \\{"id":"call_1","type":"function",
        \\"function":{"name":"lookup","arguments":"{}"}}
        \\ ]}}]}
    ;
    var parsed = try std.json.parseFromSlice(ChatCompletion, std.testing.allocator, body, .{
        .ignore_unknown_fields = true,
        .allocate = .alloc_always,
    });
    defer parsed.deinit();
    try std.testing.expectEqualStrings("tool_calls", parsed.value.choices[0].finish_reason.?);
    try std.testing.expectEqualStrings("lookup", parsed.value.choices[0].message.tool_calls[0].function.name);

    const JsonOut = struct { answer: []const u8 };
    var json_out = try parseJsonContent(JsonOut, std.testing.allocator, "{\"answer\":\"yes\"}");
    defer json_out.deinit();
    try std.testing.expectEqualStrings("yes", json_out.value.answer);
}

test "parseJsonContent rejects invalid json_object payloads" {
    const JsonOut = struct { answer: []const u8 };
    try std.testing.expectError(error.UnexpectedEndOfInput, parseJsonContent(JsonOut, std.testing.allocator, "{"));
    try std.testing.expectError(error.SyntaxError, parseJsonContent(JsonOut, std.testing.allocator, "not-json"));
    try std.testing.expectError(error.MissingField, parseJsonContent(JsonOut, std.testing.allocator, "{\"other\":\"x\"}"));
    try std.testing.expectError(error.UnexpectedEndOfInput, parseJsonContent(JsonOut, std.testing.allocator, ""));
}

test "ToolCallAssembler merges streamed argument fragments" {
    var assembler = ToolCallAssembler.init(std.testing.allocator);
    defer assembler.deinit();

    try assembler.apply(.{
        .index = 0,
        .id = "call_1",
        .function = .{ .name = "lookup", .arguments = "{\"q\":" },
    });
    try assembler.apply(.{
        .index = 0,
        .function = .{ .arguments = "\"x\"}" },
    });
    try assembler.apply(.{
        .index = 1,
        .id = "call_2",
        .function = .{ .name = "other", .arguments = "{}" },
    });

    try std.testing.expectEqual(@as(usize, 2), assembler.calls.items.len);
    try std.testing.expectEqualStrings("call_1", assembler.calls.items[0].id.items);
    try std.testing.expectEqualStrings("lookup", assembler.calls.items[0].name.items);
    try std.testing.expectEqualStrings("{\"q\":\"x\"}", assembler.calls.items[0].arguments.items);
    try std.testing.expectEqualStrings("call_2", assembler.calls.items[1].id.items);
    try std.testing.expectEqualStrings("{}", assembler.calls.items[1].arguments.items);
}
