//! DeepSeek API client for Zig 0.17.1.
//!
//! This package depends only on the Zig standard library. It has no
//! dependency on qq-api, bot-content, qq-bot, or repo-check.
//!
//! Live DeepSeek network behavior is UNVERIFIED in this repository: unit tests
//! use a local HTTP server and never call `https://api.deepseek.com`.

const std = @import("std");

pub const sse = @import("sse.zig");
pub const types = @import("types.zig");
pub const timeout = @import("timeout.zig");
pub const client = @import("client.zig");
pub const fixtures = @import("fixtures.zig");

pub const Client = client.Client;
pub const Options = client.Options;
pub const ChatStream = client.ChatStream;
pub const OwnedCompletion = client.OwnedCompletion;
pub const loadApiKey = client.loadApiKey;
pub const ChatRequest = types.ChatRequest;
pub const ChatCompletion = types.ChatCompletion;
pub const ChatCompletionChunk = types.ChatCompletionChunk;
pub const Message = types.Message;
pub const Role = types.Role;
pub const Tool = types.Tool;
pub const ToolChoice = types.ToolChoice;
pub const ResponseFormat = types.ResponseFormat;
pub const parseJsonContent = types.parseJsonContent;
pub const ToolCallAssembler = types.ToolCallAssembler;

test {
    std.testing.refAllDecls(@This());
    _ = sse;
    _ = types;
    _ = timeout;
    _ = client;
    _ = fixtures;
}
