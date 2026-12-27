# qq-api

QQ Bot API v2 protocol layer for Zig 0.17.1. This package uses only the Zig standard library.

Primary event transport is the WebSocket gateway. Webhook callbacks remain available as an optional transport.

It covers:

- Access token acquisition and refresh against `https://api.bot.qq.com/app/getAppAccessToken`
- `GET /gateway`, Identify, Heartbeat, Resume, and reconnect
- C2C (`C2C_MESSAGE_CREATE`) and group @ (`GROUP_AT_MESSAGE_CREATE`) events and replies
- REST C2C and group message sending
- Streaming C2C messages via `POST /v2/users/{user_openid}/stream_messages`
- Optional webhook HTTP callbacks with Ed25519 signature verification

This library does not depend on `packages/deepseek`, `packages/bot-content`, `apps/qq-bot`, or `internal/repo-check`.

## Credentials

Load QQ credentials from the environment:

- `QQ_BOT_APP_ID`
- `QQ_BOT_APP_SECRET`

`DEEPSEEK_API_KEY` is an application concern and is not read by this package. Do not hardcode secrets. Default logs never write secrets or QQ user message bodies.

## Build and test

From the repository root, with Zig 0.17.1:

```sh
zig build check
```

From this directory:

```sh
zig build test
```

Live QQ network calls are not part of the unit tests. See the package pull request for `UNVERIFIED` items.

## Webhook TLS

The optional webhook server speaks HTTP. Terminate TLS in a reverse proxy. QQ currently allows callback ports 80, 443, 8080, and 8443.
