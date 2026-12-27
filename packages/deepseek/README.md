# deepseek

DeepSeek Chat Completions client for Zig 0.17.1. The package uses only the Zig standard library.

`apps/qq-bot` may depend on this package. This package does not depend on `packages/qq-api`, `packages/bot-content`, `apps/qq-bot`, or `internal/repo-check`.

## Authentication

The client reads `DEEPSEEK_API_KEY` from the process environment. Do not put the key in source, config files, logs, or fixtures. `Client` keeps the key and `Authorization` header private.

## Fixtures

`src/fixtures/` holds credential-free samples for a completion, HTTP 429, SSE, and tool calls. Import them from `deepseek.fixtures`.

## Tools and JSON output

Set `tools`, `tool_choice`, and `response_format` on `ChatRequest`. When `response_format.type` is `json_object`, parse assistant `content` with `parseJsonContent`. `Client.init` returns an opaque `*Client`.

## Build and test

From this directory:

```bash
zig build check
```

`zig build test` runs the unit tests. The tests start a local HTTP server. They do not call the live DeepSeek API.

## Unverified behavior

Live requests to `https://api.deepseek.com`, including TLS, production rate-limit headers, real SSE keep-alive timing, live tool calling, and live JSON-object responses, are **UNVERIFIED**.
